import CryptoKit
import Foundation

struct CacheRecord: Codable, Equatable {
    /// Seconds since 1970.
    let createdAt: TimeInterval
    let window: Int
    let policy: AuthPolicy
    let session: SessionScope
    let secretHash: Data
    let generation: UUID?
}

/// Remembers a successful authentication for a limited time within one terminal session.
/// See docs/reuse-window.md.
struct AuthCache {
    private static let writeAttempts = 3
    static let marker = "keychain-touchid cache"
    static let servicePrefix = "keychain-touchid-cache:"

    /// A store that fails instead of asking the user, so a record left by another build is a miss, not a prompt.
    let records: any SecretStore
    /// Seconds; 0 turns the cache off.
    let window: Int
    let policy: AuthPolicy
    let session: SessionScope?
    let now: () -> Date

    /// Whether an authentication given now will be remembered.
    var isActive: Bool {
        window > 0 && session != nil
    }

    /// The record for `item` if it is recent enough and belongs to this session. The caller still has to
    /// check that it `covers` the current secret.
    func freshRecord(for item: ItemID) -> CacheRecord? {
        guard isActive, let record = currentRecord(for: item), record.session == session else {
            return nil
        }

        return record
    }

    /// Ordering writes spans sessions. Reusing an approval still requires a session match.
    private func currentRecord(for item: ItemID) -> CacheRecord? {
        // Whatever is wrong with a record — missing, unreadable, malformed — the answer is to authenticate.
        guard let bytes = try? records.read(Self.recordID(for: item)),
            let record = try? JSONDecoder().decode(CacheRecord.self, from: Data(bytes))
        else {
            return nil
        }

        guard record.window == window, record.policy == policy, isCurrent(record.createdAt) else {
            return nil
        }

        return record
    }

    private func isCurrent(_ timestamp: TimeInterval) -> Bool {
        let current = now().timeIntervalSince1970

        return (current - TimeInterval(window)...current).contains(timestamp)
    }

    /// For a record `freshRecord` returned.
    func age(of record: CacheRecord) -> TimeInterval {
        now().timeIntervalSince1970 - record.createdAt
    }

    /// Compares in constant time: a record's hash is as good as an authentication to whoever can guess it.
    static func covers(_ record: CacheRecord, secret: [UInt8]) -> Bool {
        SHA256.hash(data: secret) == record.secretHash
    }

    func remember(_ secret: [UInt8], for original: ListedItem, authenticatedAt: Date) throws {
        let createdAt = authenticatedAt.timeIntervalSince1970

        guard window > 0, let session, isCurrent(createdAt) else {
            return
        }

        let record = CacheRecord(
            createdAt: createdAt,
            window: window,
            policy: policy,
            session: session,
            secretHash: Data(SHA256.hash(data: secret)),
            generation: original.generation
        )

        // Created anew, like every value the tool stores: a record left by an earlier build could not be read.
        let encoded = try [UInt8](JSONEncoder().encode(record))
        let id = Self.recordID(for: original.id)
        let writeID = UUID()

        for attempt in 1...Self.writeAttempts {
            let previous = try previousRecord(id)
            try original.requirePresent()

            if previous != nil, let saved = currentRecord(for: original.id), saved.createdAt > createdAt,
                saved.generation == original.generation, Self.covers(saved, secret: secret)
            {
                return
            }

            do {
                try previous?.remove()
                try records.add(encoded, as: id, transfer: writeID)

                break
            } catch StoreError.changed where attempt < Self.writeAttempts {
                continue
            } catch StoreError.duplicateItem where attempt < Self.writeAttempts {
                if try records.state(of: id) == .foreign {
                    throw StoreError.duplicateItem
                }
            }
        }

        try checkAfterWrite(writeID, for: original)
    }

    private func checkAfterWrite(_ writeID: UUID, for original: ListedItem) throws {
        do {
            try original.requirePresent()
        } catch {
            // A newer approval may already have taken this write's place.
            try records.deleteIfPresent(Self.recordID(for: original.id), transfer: writeID)

            throw error
        }
    }

    private func previousRecord(_ id: ItemID) throws -> ListedItem? {
        do {
            return try records.capture(id)
        } catch StoreError.changed {
            return nil
        }
    }

    func forget(_ item: ItemID) throws {
        try records.deleteIfPresent(Self.recordID(for: item))
    }

    static func recordID(for item: ItemID) -> ItemID {
        ItemID(service: servicePrefix + item.service, account: item.account)
    }
}
