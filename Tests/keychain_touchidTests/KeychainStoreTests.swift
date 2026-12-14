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

    @Test func replaceRemovesAnItemPlantedAfterTheRemovalAndCreatesItsOwn() throws {
        var planted = false
        store.secrets[item] = bytes("old")
        store.beforeAdding = { [store] item in
            guard !planted else {
                return
            }

            // Another process creates an item with the tool's marker the moment the old one is gone.
            planted = true
            store.secrets[item] = bytes("attacker's item")
            store.unreadable.insert(item)
        }

        try store.replace(item, with: bytes("new"))

        #expect(store.secrets[item] == bytes("new"))
        #expect(store.unreadable.isEmpty)
        #expect(store.calls == ["delete", "add", "delete", "add"])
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

    @Test func replaceGivesUpWhenAnItemIsPlantedOnEveryAttempt() {
        store.secrets[item] = bytes("old")
        store.beforeAdding = { [store] item in
            store.foreignItems.insert(item)
        }

        #expect(throws: StoreError.duplicateItem) {
            try store.replace(item, with: bytes("new"))
        }

        #expect(store.secrets[item] == nil)
        #expect(store.foreignItems == [item])
        #expect(store.calls == ["delete", "add", "delete", "add", "delete", "add"])
    }
}
