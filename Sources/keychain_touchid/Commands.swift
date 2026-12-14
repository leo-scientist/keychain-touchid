import Foundation

enum PurgeError: Error {
    case cancelled
    case incomplete
}

enum OutputError: Error {
    case unsafeForTerminal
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
        let original: ListedItem

        do {
            original = try store.capture(item)
        } catch StoreError.changed {
            throw StoreError.notFound
        }

        if useCache, let reused = try reusedAuthentication(for: original) {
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
        let secret = try store.readItem(item)

        guard secret.generation == original.generation else {
            throw StoreError.changed
        }

        // A transfer can reuse a UUID. The Keychain reference identifies the original record.
        try original.requirePresent()
        try emit(secret.value)

        do {
            try cache.remember(secret.value, for: original, authenticatedAt: authenticatedAt)
        } catch StoreError.duplicateItem {
            output.note("could not remember the authentication because the cache name is already in use")
        } catch {
            output.note("could not remember the authentication: \(Failure(error).message)")
        }
    }

    private func reusedAuthentication(for original: ListedItem) throws -> (secret: [UInt8], age: Int)? {
        guard let record = cache.freshRecord(for: original.id), record.generation == original.generation else {
            return nil
        }

        let secret = try store.readItem(original.id)
        try original.requirePresent()

        let age = cache.age(of: record)

        guard (0...TimeInterval(cache.window)).contains(age), record.generation == secret.generation,
            AuthCache.covers(record, secret: secret.value)
        else {
            return nil
        }

        return (secret.value, Int(age))
    }

    private func set(_ item: ItemID) throws {
        // Decided before asking for the secret, so a refusal does not waste the user's input.
        let state = try store.state(of: item)

        guard state != .foreign else {
            throw StoreError.duplicateItem
        }

        let original = state == .own ? try store.capture(item) : nil
        let secret = try readSecret(item)

        guard let original else {
            try store.add(secret, as: item)
            forgetApproval(for: item)
            output.note("created “\(item.service)” (\(item.account))")

            return
        }

        // The marker does not prove who created the item, and a value must not be written into an item
        // somebody else created. So the item is created anew, which makes this build its only reader.
        do {
            try store.replace(original, with: secret)
        } catch let failure as ReplacementError {
            let hint = failure.cause as? StoreError == .duplicateItem ? "" : "; run set again"
            output.note(
                "the previous value of “\(item.service)” (\(item.account)) was removed and the new one "
                    + "could not be stored" + hint)

            throw failure.cause
        }

        forgetApproval(for: item)
        output.note("updated “\(item.service)” (\(item.account))")
    }

    /// Run by the build being replaced. Only ever creates the item and never touches one that exists, so a
    /// secret cannot end up in an item some other process put in its place. See docs/commands.md#receive.
    private func receive() throws {
        let (item, secret, transfer) = try HandoverRecord.decode(readRecord())

        try store.add(secret, as: item, transfer: transfer)
    }

    private func delete(_ item: ItemID) throws {
        try store.delete(item)
        forgetApproval(for: item)
    }

    private func forgetApproval(for item: ItemID) {
        do {
            try cache.forget(item)
        } catch {
            output.note("could not remove the remembered authentication: \(Failure(error).message)")
        }
    }

    private func purge() throws {
        let items = try store.snapshot(service: nil)

        guard !items.isEmpty else {
            output.note("no secrets stored")

            return
        }

        for item in items {
            output.note(DisplayText.described(item.id))
        }

        output.note("Type \"delete\" to remove all listed secrets from the Keychain.")

        guard confirmPurge() else {
            throw PurgeError.cancelled
        }

        // Displayed names may be truncated or sanitized. Keep the original bytes for deletion.
        var failed = false

        for entry in items {
            let item = entry.id

            do {
                _ = try Arguments.item(service: item.service, account: item.account)
                try entry.remove()
                forgetApproval(for: item)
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
        guard output.isTerminal else {
            return try output.write(secret)
        }

        guard let text = String(bytes: secret, encoding: .utf8),
            !text.unicodeScalars.contains(where: DisplayText.isUnsafe)
        else {
            throw OutputError.unsafeForTerminal
        }

        try output.write(secret + [UInt8(ascii: "\n")])
    }
}
