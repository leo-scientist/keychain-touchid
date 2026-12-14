import Foundation

enum PurgeError: Error {
    case cancelled
    case incomplete
}

struct Output {
    /// Standard output: secrets and listings only.
    let write: ([UInt8]) throws -> Void
    /// Standard error: everything meant for a person.
    let note: (String) -> Void
    let isTerminal: Bool
}

/// The flow of each command. See docs/commands.md.
struct Commands {
    let store: any SecretStore
    let authenticator: any Authenticator
    let requester: Requester
    let readSecret: (ItemID) throws -> [UInt8]
    let cache: AuthCache
    let handover: () async throws -> Void
    /// The bytes the build being replaced sends to `receive`.
    let readRecord: () throws -> [UInt8]
    let confirmPurge: () -> Bool
    let output: Output

    func run(_ command: Command) async throws {
        switch command {
        case let .get(item, useCache):
            try await get(store.resolved(item), useCache: useCache)
        case let .set(item):
            try set(store.resolved(item))
        case let .delete(item):
            try delete(store.resolved(item))
        case let .list(service):
            try list(service: service)
        case .handover:
            try await handover()
        case .receive:
            try receive()
        case .purge:
            try purge()
        }
    }

    private func get(_ item: ItemID, useCache: Bool) async throws {
        // Checked first so that a missing item never costs the user an authentication prompt.
        guard try store.state(of: item) == .own else {
            throw StoreError.notFound
        }

        if useCache, let reused = try reusedAuthentication(for: item) {
            try emit(reused.secret)
            output.note("authentication reused from \(reused.age) s ago")

            return
        }

        let reason = PromptText.reason(
            for: item,
            requester: requester,
            reuseSeconds: cache.isActive ? cache.window : nil
        )
        try await authenticator.authenticate(reason: reason)
        let authenticatedAt = cache.now()
        let secret = try store.read(item)
        try emit(secret)

        do {
            try cache.remember(secret, for: item, authenticatedAt: authenticatedAt)
        } catch StoreError.duplicateItem {
            output.note("could not remember the authentication because the cache name is already in use")
        } catch {
            output.note("could not remember the authentication: \(Failure(error).message)")
        }
    }

    private func reusedAuthentication(for item: ItemID) throws -> (secret: [UInt8], age: Int)? {
        guard let record = cache.freshRecord(for: item) else {
            return nil
        }

        let secret = try store.read(item)

        let age = cache.age(of: record)

        guard (0...cache.window).contains(age), AuthCache.covers(record, secret: secret) else {
            return nil
        }

        return (secret, age)
    }

    private func set(_ item: ItemID) throws {
        // Decided before asking for the secret, so a refusal does not waste the user's input.
        let state = try store.state(of: item)

        guard state != .foreign else {
            throw StoreError.duplicateItem
        }

        let secret = try readSecret(item)

        guard state == .own else {
            try store.add(secret, as: item)
            output.note("created “\(item.service)” (\(item.account))")

            return
        }

        // The marker does not prove who created the item, and a value must not be written into an item
        // somebody else created. So the item is created anew, which makes this build its only reader.
        do {
            try store.replace(item, with: secret)
        } catch StoreError.changed {
            throw StoreError.changed
        } catch {
            // The old value is never read, since that would be a read without authentication, so it cannot
            // be put back. The user has to know when it is gone.
            if let current = try? store.state(of: item), current != .own {
                output.note(
                    "the previous value of “\(item.service)” (\(item.account)) was removed and the new one "
                        + "could not be stored; run set again")
            }

            throw error
        }

        output.note("updated “\(item.service)” (\(item.account))")
    }

    /// Run by the build being replaced. Only ever creates the item and never touches one that exists, so a
    /// secret cannot end up in an item some other process put in its place. See docs/commands.md#receive.
    private func receive() throws {
        let (item, secret) = try HandoverRecord.decode(readRecord())

        try store.add(secret, as: item)
    }

    private func delete(_ item: ItemID) throws {
        try store.delete(item)

        do {
            try cache.forget(item)
        } catch {
            output.note("could not remove the remembered authentication: \(Failure(error).message)")
        }
    }

    private func purge() throws {
        let items = try store.list(service: nil)

        guard !items.isEmpty else {
            output.note("no secrets stored")

            return
        }

        for item in items {
            output.note(DisplayText.described(item))
        }

        output.note("Type \"delete\" to remove all listed secrets from the Keychain.")

        guard confirmPurge() else {
            throw PurgeError.cancelled
        }

        // Displayed names may be truncated or sanitized. Keep the original bytes for deletion.
        var failed = false

        for item in items {
            do {
                let validated = try Arguments.item(service: item.service, account: item.account)
                try delete(validated)
                output.note("removed \(DisplayText.described(item))")
            } catch {
                failed = true
                output.note("skipped \(DisplayText.described(item)) — \(Failure(error).message)")
            }
        }

        if failed {
            throw PurgeError.incomplete
        }
    }

    private func list(service: String?) throws {
        // Names come from the Keychain, where any process may have put them: one item must stay one line.
        let lines = try store.list(service: service).map { item in
            let service = DisplayText.sanitized(item.service, maxLength: Arguments.maxNameLength)
            let account = DisplayText.sanitized(item.account, maxLength: Arguments.maxNameLength)

            return "\(service)\t\(account)\n"
        }

        try output.write(Array(lines.joined().utf8))
    }

    private func emit(_ secret: [UInt8]) throws {
        try output.write(output.isTerminal ? secret + [UInt8(ascii: "\n")] : secret)
    }
}
