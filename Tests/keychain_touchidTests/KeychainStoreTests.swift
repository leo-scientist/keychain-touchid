import Foundation
import Security
import Testing
@testable import keychain_touchid

@Suite(.serialized) struct KeychainStoreTests {
    private let item = ItemID(service: "kt-test", account: "sam")
    private let keychain: TemporaryKeychain
    private let store: KeychainStore

    init() throws {
        keychain = try TemporaryKeychain()
        store = keychain.store()
    }

    @Test func addedItemIsOwnAndReadable() throws {
        #expect(try store.state(of: item) == .absent)

        try store.add(bytes("value-1"), as: item)

        #expect(try store.state(of: item) == .own)
        #expect(try store.read(item) == bytes("value-1"))
    }

    @Test func replaceCreatesTheItemAnewWithTheNewValue() throws {
        try store.add(bytes("value-1"), as: item)
        try store.replace(item, with: bytes("value-2"))

        #expect(try store.read(item) == bytes("value-2"))
        #expect(try store.list(service: nil) == [item])
    }

    @Test func staleReferenceCannotDeleteAReplacementWithTheSameName() throws {
        try store.add(bytes("old"), as: item)
        let old = try store.readItem(item)
        try store.replace(item, with: bytes("new"))

        #expect(throws: StoreError.changed) { try old.remove() }
        #expect(try store.read(item) == bytes("new"))
    }

    @Test(arguments: ["description", "account", "service", "generation"])
    func capturedRemovalRejectsMetadataEditedInPlace(attribute: String) throws {
        try store.add(bytes("value"), as: item)
        let listed = try #require(try store.snapshot(service: nil).first)
        let read = try store.readItem(item)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecMatchSearchList as String: [keychain.reference],
            kSecAttrService as String: item.service,
            kSecAttrAccount as String: item.account,
        ]
        let changes: [String: Any] =
            switch attribute {
            case "description": [kSecAttrDescription as String: "other"]
            case "account": [kSecAttrAccount as String: "other"]
            case "service": [kSecAttrService as String: "other"]
            default: [kSecAttrGeneric as String: Data(UUID().uuidString.utf8)]
            }

        try #require(SecItemUpdate(query as CFDictionary, changes as CFDictionary) == errSecSuccess)
        #expect(throws: StoreError.changed) { try listed.requirePresent() }
        #expect(throws: StoreError.changed) { try listed.remove() }
        #expect(throws: StoreError.changed) { try read.remove() }

        if attribute == "description" {
            #expect(try store.state(of: item) == .foreign)
        } else {
            #expect(try store.list(service: nil).count == 1)
        }
    }

    @Test func failedHandOverRestoresOriginalItemsInAFileKeychain() async throws {
        struct InterruptedSuccessor: Successor {
            let destination: KeychainStore
            let last: ItemID

            func verify() {}

            func store(_ secret: [UInt8], as item: ItemID, transfer: UUID) throws {
                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecMatchSearchList as String: [destination.keychain],
                    kSecAttrService as String: "keytap-recovered-\(transfer.uuidString)",
                    kSecAttrAccount as String: item.account,
                    kSecReturnAttributes as String: true,
                ]
                var result: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &result)
                #expect(status == errSecSuccess)
                let attributes = result as? [String: Any]
                #expect(attributes?[kSecAttrComment as String] as? String == item.service)

                try destination.add(secret, as: item, transfer: transfer)

                // The receiver exits after creation, before reporting success.
                if item == last {
                    throw HandoverError(message: "interrupted")
                }
            }
        }

        let last = ItemID(service: "z-last", account: "sam")
        try store.add([0, 0xFF], as: item)
        try store.add(bytes("other"), as: last)
        let handover = Handover(
            store: store,
            authenticator: FakeAuthenticator(),
            requester: Requester(name: "make", origin: nil),
            successor: InterruptedSuccessor(destination: store, last: last),
            output: Output(write: { _ in }, note: { _ in }, isTerminal: false)
        )

        await #expect(throws: HandoverError(message: "interrupted")) {
            try await handover.run()
        }

        #expect(try store.list(service: nil) == [item, last])
        #expect(try store.read(item) == [0, 0xFF])
        #expect(try store.read(last) == bytes("other"))
    }

    @Test func retryKeepsRecoveryMetadataButTransfersAnOrdinaryLookalike() async throws {
        struct Receiver: Successor {
            let destination: KeychainStore

            func verify() {}

            func store(_ secret: [UInt8], as item: ItemID, transfer: UUID) throws {
                try destination.add(secret, as: item, transfer: transfer)
            }
        }

        let id = UUID()
        let recovery = ItemID(service: "keytap-recovered-\(id.uuidString)", account: "sam")
        let ordinary = ItemID(service: recovery.service, account: "alice")
        try store.add(bytes("backup"), as: recovery, transfer: id, originalService: item.service)
        try store.add(bytes("normal"), as: ordinary)
        let oldGeneration = try store.readItem(ordinary).generation
        let handover = Handover(
            store: store, authenticator: FakeAuthenticator(), requester: Requester(name: "make", origin: nil),
            successor: Receiver(destination: store),
            output: Output(write: { _ in }, note: { _ in }, isTerminal: false)
        )

        try await handover.run()

        #expect(try store.capture(recovery).originalService == item.service)
        #expect(try store.readItem(recovery).generation == id)
        #expect(try store.readItem(ordinary).generation != oldGeneration)
        #expect(try store.read(ordinary) == bytes("normal"))
    }

    @Test func transferCleanupMatchesOnlyTheTaggedItem() throws {
        let transfer = UUID()
        try store.add(bytes("original"), as: item, transfer: transfer)
        try store.deleteIfPresent(item, transfer: UUID())
        #expect(try store.read(item) == bytes("original"))

        try store.delete(item, transfer: transfer)
        try store.add(bytes("new"), as: item)
        try store.deleteIfPresent(item, transfer: transfer)
        #expect(try store.read(item) == bytes("new"))
    }

    @Test func replaceLeavesAForeignItemAlone() throws {
        try keychain.addForeignItem(item)

        #expect(throws: StoreError.changed) {
            try store.replace(item, with: bytes("value"))
        }

        #expect(try store.state(of: item) == .foreign)
    }

    @Test func replaceRefusesWhenTheOriginalHasDisappeared() throws {
        #expect(throws: StoreError.changed) {
            try store.replace(item, with: bytes("value"))
        }

        #expect(try store.state(of: item) == .absent)
    }

    @Test func addingTwiceIsRejected() throws {
        try store.add(bytes("value-1"), as: item)

        #expect(throws: StoreError.duplicateItem) {
            try store.add(bytes("value-2"), as: item)
        }

        #expect(try store.read(item) == bytes("value-1"))
    }

    /// The table in docs/keychain.md#operations. A read refused for want of trust or of user interaction must be
    /// `accessDenied`: the hand-over leaves such a secret where it is, and the reuse window counts it as no record.
    @Test(arguments: [
        (errSecItemNotFound, StoreError.notFound),
        (errSecDuplicateItem, .duplicateItem),
        (errSecAuthFailed, .accessDenied),
        (errSecUserCanceled, .accessDenied),
        (errSecInteractionNotAllowed, .accessDenied),
        (errSecIO, .unexpected(errSecIO)),
    ])
    func keychainStatusesMapAsDocumented(status: OSStatus, expected: StoreError) {
        #expect(KeychainStore.error(for: status) == expected)
    }

    /// In a throwaway keychain the refusal comes as `errSecAuthFailed`; on the login keychain it can also be
    /// `errSecInteractionNotAllowed`, which the table above covers.
    @Test func readingAnItemThisBuildIsNotTrustedWithIsDenied() throws {
        try keychain.addUntrustedItem(item)

        #expect(try store.state(of: item) == .own)
        #expect(throws: StoreError.accessDenied) {
            try store.read(item)
        }
    }

    @Test func foreignItemIsRecognisedAndLeftAlone() throws {
        try keychain.addForeignItem(item)

        #expect(try store.state(of: item) == .foreign)
        #expect(try store.list(service: nil).isEmpty)

        #expect(throws: StoreError.notFound) {
            try store.read(item)
        }

        #expect(throws: StoreError.notFound) {
            try store.delete(item)
        }

        #expect(throws: StoreError.duplicateItem) {
            try store.add(bytes("value"), as: item)
        }
    }

    @Test func deleteRemovesTheItemOnce() throws {
        try store.add(bytes("value-1"), as: item)
        try store.delete(item)

        #expect(try store.state(of: item) == .absent)

        #expect(throws: StoreError.notFound) {
            try store.delete(item)
        }
    }

    @Test func missingItemIsReportedAsNotFound() {
        #expect(throws: StoreError.notFound) {
            try store.read(item)
        }

        #expect(throws: StoreError.notFound) {
            try store.delete(item)
        }
    }

    @Test func listIsSortedAndFilteredByService() throws {
        let other = ItemID(service: "kt-other", account: "sam")
        let second = ItemID(service: "kt-test", account: "alice")

        for entry in [item, other, second] {
            try store.add(bytes("value"), as: entry)
        }

        #expect(try store.list(service: nil) == [other, second, item])
        #expect(try store.list(service: "kt-test") == [second, item])
        #expect(try store.list(service: "kt-missing").isEmpty)
    }

    @Test func newAccountKeepsItsOwnSpellingOfAnExistingService() throws {
        let legacy = ItemID(service: "cafe\u{301}", account: "alice")
        let requested = ItemID(service: "café", account: "sam")
        try store.add(bytes("existing"), as: legacy)

        let resolved = try store.resolved(requested)

        #expect(bytes(resolved.service) == bytes(requested.service))
        #expect(resolved.account == requested.account)
        #expect(try store.state(of: resolved) == .absent)
    }

    @Test func secretBytesSurviveUnchanged() throws {
        let binary: [UInt8] = [0x00, 0xFF, 0xFE, 0x0A, 0x80, 0x00]

        try store.add(binary, as: item)

        #expect(try store.read(item) == binary)
    }

    @Test func deleteIfPresentRemovesOnlyMarkedItems() throws {
        let other = ItemID(service: "kt-other", account: "sam")
        try store.add(bytes("value"), as: item)
        try keychain.addForeignItem(other)

        try store.deleteIfPresent(item)
        try store.deleteIfPresent(other)
        try store.deleteIfPresent(ItemID(service: "kt-missing", account: "sam"))

        #expect(try store.state(of: item) == .absent)
        #expect(try store.state(of: other) == .foreign)
    }

    @Test func reportsWhetherTheKeychainIsLocked() throws {
        try store.add(bytes("value"), as: item)

        #expect(try !store.isLocked())

        keychain.lock()

        // Nothing is read here: reading a locked keychain is what makes the system offer to unlock it.
        #expect(try store.isLocked())
    }

    @Test func replaceOnALockedKeychainLeavesTheItem() throws {
        try store.add(bytes("value"), as: item)
        keychain.lock()

        #expect(throws: StoreError.locked) {
            try store.replace(item, with: bytes("other"))
        }

        // Looked at through its attributes only, which a locked keychain still shows without asking.
        #expect(try store.state(of: item) == .own)
    }

    @Test func operationsStayInsideTheStoresKeychain() throws {
        let elsewhere = try TemporaryKeychain()
        try elsewhere.addForeignItem(item)

        #expect(try store.state(of: item) == .absent)

        try store.add(bytes("initial"), as: item)
        try store.replace(item, with: bytes("value"))
        try store.deleteIfPresent(item)

        #expect(try elsewhere.store().state(of: item) == .foreign)
    }

    @Test func storesWithDifferentMarkersDoNotSeeEachOther() throws {
        let cacheStore = keychain.store(marker: AuthCache.marker)

        try store.add(bytes("value"), as: item)

        #expect(try cacheStore.state(of: item) == .foreign)
        #expect(try cacheStore.list(service: nil).isEmpty)
    }

    @Test func opensAKeychainFileThatExists() throws {
        try store.add(bytes("value"), as: item)

        let reopened = try KeychainStore.keychain(at: keychain.path)

        #expect(try KeychainStore(keychain: reopened, allowsUserInteraction: false).read(item) == bytes("value"))
    }

    /// A search in a keychain that does not exist finds nothing: without the error, `handover` run as another
    /// user would report no secrets and let the update go on.
    @Test func keychainFileThatDoesNotExistIsAnError() {
        #expect(throws: StoreError.unexpected(errSecNoSuchKeychain)) {
            try KeychainStore.keychain(at: TemporaryKeychain.unusedPath())
        }
    }
}

/// `replace` over a fake store, where an item can be put in the way between the removal and the creation.
@Suite struct SecretStoreTests {
    private let item = ItemID(service: "op-token", account: "sam")
    private let store = FakeStore()

    @Test func replacePreservesAConcurrentWriteAfterRemoval() {
        var planted = false
        store.secrets[item] = bytes("old")
        store.beforeAdding = { [store] item in
            guard !planted else {
                return
            }

            planted = true
            store.secrets[item] = bytes("other writer")
        }

        #expect(throws: ReplacementError.self) {
            try store.replace(item, with: bytes("new"))
        }

        #expect(store.secrets[item] == bytes("other writer"))
        #expect(store.calls == ["delete", "add"])
    }

    @Test func replaceOnALockedKeychainRemovesNothing() {
        store.secrets[item] = bytes("old")
        store.locked = true

        #expect(throws: StoreError.locked) {
            try store.replace(item, with: bytes("new"))
        }

        #expect(store.secrets[item] == bytes("old"))
        #expect(store.calls.isEmpty)
    }

    @Test func replacePreservesAForeignItemAfterRemoval() {
        store.secrets[item] = bytes("old")
        store.beforeAdding = { [store] item in
            store.foreignItems.insert(item)
        }

        #expect(throws: ReplacementError.self) {
            try store.replace(item, with: bytes("new"))
        }

        #expect(store.secrets[item] == nil)
        #expect(store.foreignItems == [item])
        #expect(store.calls == ["delete", "add"])
    }
}
