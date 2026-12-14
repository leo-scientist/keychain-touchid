import Foundation

struct HandoverError: Error, Equatable {
    let message: String
}

/// One secret on its way to the successor: both names and the value, as exact bytes.
///
/// The names travel here rather than as program arguments: Foundation rewrites the characters of arguments,
/// and the Keychain compares names byte for byte.
enum HandoverRecord {
    /// A name has at most `Arguments.maxNameLength` scalars of at most four bytes each.
    private static let maxNameBytes = 4 * Arguments.maxNameLength
    private static let lengthSize = MemoryLayout<UInt32>.size
    private static let legacyFields = 3
    private static let transferLength = 36

    static let maxEncodedSize =
        (legacyFields + 1) * lengthSize + 2 * maxNameBytes + SecretInput.maxPipedBytes
        + transferLength

    /// Older installations send only the first three length-prefixed fields.
    static func encode(_ secret: [UInt8], for item: ItemID, transfer: UUID? = nil) -> [UInt8] {
        let fields = [Array(item.service.utf8), Array(item.account.utf8), secret]
        let tag = transfer.map { [Array($0.uuidString.utf8)] } ?? []

        return (fields + tag).flatMap { field in
            withUnsafeBytes(of: UInt32(field.count).bigEndian) { Array($0) } + field
        }
    }

    static func decode(_ bytes: [UInt8]) throws -> (item: ItemID, secret: [UInt8], transfer: UUID?) {
        let fields = try fields(of: bytes)

        guard let service = String(bytes: fields[0], encoding: .utf8),
            let account = String(bytes: fields[1], encoding: .utf8)
        else {
            throw HandoverError(message: "the handed-over names are not valid text")
        }

        let secret = Array(fields[2])

        guard !secret.isEmpty, secret.count <= SecretInput.maxPipedBytes else {
            throw HandoverError(message: "the handed-over secret is empty or too large")
        }

        guard let item = try? Arguments.item(service: service, account: account) else {
            throw HandoverError(message: "the handed-over names are not ones this tool stores")
        }

        guard fields.count > legacyFields else {
            return (item, secret, nil)
        }

        let tag = fields[legacyFields]

        guard tag.count == transferLength, let transfer = UUID(uuidString: String(decoding: tag, as: UTF8.self)) else {
            throw HandoverError(message: "the transfer identifier is malformed")
        }

        return (item, secret, transfer)
    }

    private static func fields(of bytes: [UInt8]) throws -> [ArraySlice<UInt8>] {
        var fields = [ArraySlice<UInt8>]()
        var rest = bytes[...]

        while fields.count <= legacyFields, rest.count >= lengthSize {
            let length = rest.prefix(lengthSize).reduce(0) { $0 << 8 | Int($1) }
            let body = rest.dropFirst(lengthSize)

            guard length <= body.count else {
                break
            }

            fields.append(body.prefix(length))
            rest = body.dropFirst(length)
        }

        guard fields.count >= legacyFields, rest.isEmpty else {
            throw HandoverError(message: "the handed-over record is malformed")
        }

        return fields
    }
}

/// The build that is about to replace this one.
protocol Successor {
    /// Throws unless the successor is in place and can be changed by root only.
    func verify() throws
    /// Has the successor create the item, so that the Keychain trusts the successor, and only it, to read it.
    func store(_ secret: [UInt8], as item: ItemID, transfer: UUID) throws
}

/// Moves readable secrets while the Keychain still trusts this build. On failure it tries to restore
/// the items it removed. See docs/installation.md#updating.
struct Handover {
    private static let attempts = 3

    private static func recoveryService(_ id: UUID) -> String {
        "keytap-recovered-\(id.uuidString)"
    }

    private struct Transfer {
        let item: ItemID
        let secret: [UInt8]
        let id = UUID()

        var recovery: ItemID {
            ItemID(service: recoveryService(id), account: item.account)
        }
    }

    /// Fails instead of asking the user, so a secret this build may not read is left alone, not prompted for.
    let store: any SecretStore
    let authenticator: any Authenticator
    let requester: Requester
    let successor: any Successor
    let output: Output

    func run() async throws {
        let items = try store.snapshot(service: nil).compactMap { entry -> ItemID? in
            // Moving a leftover copy as a normal secret would erase its original service.
            guard let id = entry.generation, entry.id.service == Self.recoveryService(id),
                entry.originalService?.isEmpty == false
            else {
                return entry.id
            }

            output.note("kept recovery copy \(DisplayText.described(entry.id)). Check its comment in Keychain Access.")

            return nil
        }

        guard !items.isEmpty else {
            output.note("no secrets to hand over")

            return
        }

        try successor.verify()

        try requireUnlocked()

        try await authenticator.authenticate(
            reason: PromptText.handoverReason(count: items.count, requester: requester)
        )

        try requireUnlocked()
        let left = try handOver(items)
        output.note("handed over \(items.count - left.count) of \(items.count) secrets to the new build")

        if !left.isEmpty {
            output.note(
                "not handed over, because this build is not trusted to read them or their names "
                    + "are not ones it stores: \(left.map(DisplayText.described).joined(separator: ", "))")
        }
    }

    /// - Returns: the items that were left as they are.
    private func handOver(_ items: [ItemID]) throws -> [ItemID] {
        var handed = [Transfer]()
        var left = [ItemID]()

        for item in items {
            var pendingID: UUID?

            do {
                guard let secret = try secretToHandOver(item) else {
                    left.append(item)

                    continue
                }

                let transfer = try prepare(secret, for: item)
                pendingID = transfer.id
                handed.append(transfer)
                try move(transfer)
            } catch {
                restore(handed, pendingID: pendingID)

                throw error
            }
        }

        handed.forEach(discardBackup)

        return left
    }

    private func secretToHandOver(_ item: ItemID) throws -> StoredSecret? {
        // The marker can be put on any item by anyone; only names this tool accepts are passed on.
        guard (try? Arguments.item(service: item.service, account: item.account)) != nil else {
            return nil
        }

        do {
            return try store.readItem(item)
        } catch StoreError.accessDenied {
            // A locked keychain and a lack of trust give the same error.
            try requireUnlocked()

            return nil
        }
    }

    private func requireUnlocked() throws {
        guard try !store.isLocked() else {
            throw HandoverError(message: "the keychain is locked; unlock it and run the update again")
        }
    }

    private func prepare(_ secret: StoredSecret, for item: ItemID) throws -> Transfer {
        try requireUnlocked()
        let transfer = Transfer(item: item, secret: secret.value)
        try store.add(secret.value, as: transfer.recovery, transfer: transfer.id, originalService: item.service)

        do {
            // A locked keychain still allows deletion but prevents recreation.
            try requireUnlocked()
            try secret.remove()
        } catch {
            discardBackup(transfer)

            throw error
        }

        return transfer
    }

    private func move(_ transfer: Transfer) throws {
        for attempt in 1...Self.attempts {
            do {
                return try successor.store(transfer.secret, as: transfer.item, transfer: transfer.id)
            } catch let failure where attempt < Self.attempts {
                try requireUnlocked()

                guard try store.state(of: transfer.item) == .absent else {
                    throw failure
                }
            }
        }
    }

    private func restore(_ handed: [Transfer], pendingID: UUID?) {
        var restoredAll = true

        for transfer in handed {
            do {
                try requireUnlocked()

                do {
                    try store.delete(transfer.item, transfer: transfer.id)
                } catch StoreError.notFound {
                    // Only an unconfirmed receiver may have failed before creating its item.
                    guard transfer.id == pendingID else {
                        throw StoreError.changed
                    }
                }

                try store.add(transfer.secret, as: transfer.item)
                discardBackup(transfer)
            } catch {
                restoredAll = false
                output.note(
                    "could not restore \(DisplayText.described(transfer.item)): \(Failure(error).message); "
                        + "recovery copy: \(DisplayText.described(transfer.recovery))")
            }
        }

        if restoredAll && !handed.isEmpty {
            output.note("the hand-over was undone; every secret is back with this build")
        }
    }

    private func discardBackup(_ transfer: Transfer) {
        do {
            try store.deleteIfPresent(transfer.recovery, transfer: transfer.id)
        } catch {
            output.note(
                "could not remove recovery copy \(DisplayText.described(transfer.recovery)): \(Failure(error).message)")
        }
    }
}

/// The new build at the fixed place where `make update` puts it before replacing the installed one.
struct InstalledSuccessor: Successor {
    static let defaultPath = InstallationLock.directory + "/keytap.new"

    let path: String
    let trust: RootOwned

    init(path: String = defaultPath, trust: RootOwned = .system) {
        self.path = path
        self.trust = trust
    }

    func verify() throws {
        do {
            try trust.verifyBuild(at: path)
        } catch {
            throw HandoverError(message: error.message)
        }
    }

    func store(_ secret: [UInt8], as item: ItemID, transfer: UUID) throws {
        guard try run(["receive"], input: HandoverRecord.encode(secret, for: item, transfer: transfer)) else {
            throw HandoverError(message: "the new build could not store \(DisplayText.described(item))")
        }
    }

    /// - Returns: whether the successor ran and reported success.
    private func run(_ arguments: [String], input: [UInt8]) throws -> Bool {
        // If the successor exits without reading its input, the write must fail as an error rather than
        // end this process between removing a secret and taking it back.
        signal(SIGPIPE, SIG_IGN)

        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = [:]
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            throw HandoverError(message: "the new build could not be started: \(error.localizedDescription)")
        }

        // A failed write means the successor has gone; its exit status below says so.
        try? pipe.fileHandleForWriting.write(contentsOf: Data(input))
        try? pipe.fileHandleForWriting.close()
        process.waitUntilExit()

        return process.terminationReason == .exit && process.terminationStatus == 0
    }
}
