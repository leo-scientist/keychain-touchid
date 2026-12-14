import Foundation
import Testing
@testable import keychain_touchid

@Suite struct CommandsTests {
    private let item = CommandHarness.item
    private let harness = CommandHarness()

    // MARK: get

    @Test func getPrintsExactBytesAfterAuthentication() async throws {
        let secret = bytes("\u{1B}[2J") + [0x00, 0xFF, 0x0A]
        harness.store.secrets[item] = secret

        try await harness.commands().run(.get(item, useCache: true))

        #expect(harness.written == [secret])
        #expect(harness.authenticator.reasons == ["give the secret “op-token” (sam) to zsh, running in Terminal"])
    }

    @Test func getAppendsNewlineOnlyForATerminal() async throws {
        harness.store.secrets[item] = bytes("token")

        try await harness.commands(isTerminal: true).run(.get(item, useCache: true))

        #expect(harness.written == [bytes("token\n")])
    }

    @Test(arguments: [[UInt8(0xFF)], bytes("\u{1B}[2J")])
    func getRefusesUnsafeTerminalOutput(secret: [UInt8]) async throws {
        harness.store.secrets[item] = secret

        let error = try await #require(throws: (any Error).self) {
            try await harness.commands(window: 60, isTerminal: true).run(.get(item, useCache: true))
        }
        let failure = Failure(error)

        #expect(failure.code == .failure)
        #expect(failure.message.contains("redirect"))
        #expect(harness.written.isEmpty)
        #expect(harness.records.secrets.isEmpty)
    }

    @Test func failedOutputDoesNotOpenAReuseWindow() async {
        harness.store.secrets[item] = bytes("token")
        harness.writeError = CocoaError(.fileWriteUnknown)

        await #expect(throws: CocoaError(.fileWriteUnknown)) {
            try await harness.commands(window: 60).run(.get(item, useCache: true))
        }

        #expect(harness.authenticator.reasons.count == 1)
        #expect(harness.records.secrets.isEmpty)
    }

    @Test func deniedAuthenticationNeverReachesTheKeychain() async {
        harness.store.secrets[item] = bytes("token")
        harness.authenticator.error = AuthenticationError(message: "cancelled")

        await #expect(throws: AuthenticationError(message: "cancelled")) {
            try await harness.commands(window: 60).run(.get(item, useCache: true))
        }

        #expect(!harness.store.calls.contains("read"))
        #expect(harness.written.isEmpty)
        #expect(!harness.records.calls.contains("add"))
    }

    @Test func missingItemDoesNotAskForAuthentication() async {
        await #expect(throws: StoreError.notFound) {
            try await harness.commands().run(.get(item, useCache: true))
        }

        #expect(harness.authenticator.reasons.isEmpty)
        #expect(harness.written.isEmpty)
    }

    @Test func foreignItemIsNotFound() async {
        harness.store.foreignItems = [item]

        await #expect(throws: StoreError.notFound) {
            try await harness.commands().run(.get(item, useCache: true))
        }

        #expect(harness.authenticator.reasons.isEmpty)
    }

    // MARK: set, delete, list

    @Test func setCreatesANewItemWithoutAuthentication() async throws {
        try await harness.commands().run(.set(item))

        #expect(harness.store.secrets[item] == bytes("typed"))
        #expect(harness.store.calls == ["add"])
        #expect(harness.authenticator.reasons.isEmpty)
    }

    @Test func setReplacesAnOwnItemByCreatingItAnew() async throws {
        harness.store.secrets[item] = bytes("old")

        try await harness.commands().run(.set(item))

        #expect(harness.store.secrets[item] == bytes("typed"))
        // The old value is never read: nothing but `get` and the hand-over reads one, and only after authentication.
        #expect(harness.store.calls == ["delete", "add"])
        #expect(harness.notes == ["updated “op-token” (sam)"])
        #expect(harness.authenticator.reasons.isEmpty)
    }

    @Test func restoringAPreviousValueDoesNotRestoreItsApproval() async throws {
        harness.store.secrets[item] = bytes("original")
        let commands = harness.commands(window: 60)

        try await commands.run(.get(item, useCache: true))
        harness.typedSecret = bytes("interim")
        try await commands.run(.set(item))
        harness.typedSecret = bytes("original")
        try await commands.run(.set(item))
        try await commands.run(.get(item, useCache: true))

        #expect(harness.authenticator.reasons.count == 2)
        #expect(harness.written == [bytes("original"), bytes("original")])
    }

    @Test func survivingApprovalCannotAuthorizeAnIdenticalReplacement() async throws {
        let commands = harness.commands(window: 60)
        let record = AuthCache.recordID(for: item)
        try await commands.run(.set(item))
        try await commands.run(.get(item, useCache: true))
        let approval = try #require(harness.records.secrets[record])
        harness.records.failingDeletes = [record]

        try await commands.run(.set(item))
        try #require(harness.records.secrets[record] == approval)
        let callsBeforeDenial = harness.store.calls
        harness.authenticator.error = AuthenticationError(message: "denied")

        await #expect(throws: AuthenticationError(message: "denied")) {
            try await commands.run(.get(item, useCache: true))
        }

        #expect(harness.authenticator.reasons.count == 2)
        #expect(harness.store.calls == callsBeforeDenial)
        #expect(harness.written == [harness.typedSecret])
    }

    @Test func creatingAnItemClearsAnyApprovalLeftUnderItsName() async throws {
        harness.store.secrets[item] = harness.typedSecret
        let commands = harness.commands(window: 60)
        try await commands.run(.get(item, useCache: true))
        try #require(harness.records.secrets[AuthCache.recordID(for: item)] != nil)
        harness.store.secrets[item] = nil

        try await commands.run(.set(item))

        #expect(harness.records.secrets.isEmpty)
    }

    @Test func setReplacesAnItemThisBuildMayNotRead() async throws {
        // An item with the tool's marker that some other program, or an older build, created.
        harness.store.secrets[item] = bytes("someone's item")
        harness.store.unreadable = [item]

        try await harness.commands().run(.set(item))

        #expect(harness.store.secrets[item] == bytes("typed"))
        #expect(harness.store.unreadable.isEmpty)
        #expect(harness.notes == ["updated “op-token” (sam)"])
    }

    @Test func setLeavesTheOldValueWhenNoSecretIsEntered() async {
        harness.store.secrets[item] = bytes("old")
        harness.inputError = .empty

        await #expect(throws: InputError.empty) {
            try await harness.commands().run(.set(item))
        }

        #expect(harness.store.secrets[item] == bytes("old"))
        #expect(harness.store.calls.isEmpty)
    }

    @Test func setOnALockedKeychainLeavesTheOldValue() async {
        harness.store.secrets[item] = bytes("old")
        harness.store.locked = true

        await #expect(throws: StoreError.locked) {
            try await harness.commands().run(.set(item))
        }

        #expect(harness.store.secrets[item] == bytes("old"))
        #expect(harness.store.calls.isEmpty)
        #expect(harness.notes.isEmpty)
    }

    @Test(arguments: [true, false])
    func setReportsFailedCreationAfterRemovalEvenIfTheStoreBecomesUnavailable(unavailable: Bool) async {
        harness.store.secrets[item] = bytes("old")
        harness.store.failingAdds = [item]

        harness.store.beforeAdding = { [weak harness] _ in
            harness?.store.stateError = unavailable ? .unexpected(errSecIO) : nil
        }

        await #expect(throws: StoreError.unexpected(errSecIO)) {
            try await harness.commands().run(.set(item))
        }

        #expect(harness.store.secrets[item] == nil)
        #expect(
            harness.notes == [
                "the previous value of “op-token” (sam) was removed and the new one could not be stored; run set again"
            ])
    }

    @Test(arguments: [true, false])
    func setReportsTheLostValueIfAnotherWriterClaimsTheNameAfterRemoval(foreign: Bool) async throws {
        let store = harness.store
        store.secrets[item] = bytes("old")
        store.beforeAdding = { [weak store] name in
            if foreign {
                store?.foreignItems.insert(name)
            } else {
                store?.secrets[name] = bytes("other writer")
            }
        }

        await #expect(throws: StoreError.duplicateItem) {
            try await harness.commands().run(.set(item))
        }

        #expect(try store.state(of: item) == (foreign ? .foreign : .own))
        #expect(
            harness.notes == ["the previous value of “op-token” (sam) was removed and the new one could not be stored"])
    }

    @Test func setOnANewNameLeavesAloneAnItemThatAppearsMeanwhile() async {
        harness.whileEnteringSecret = { [harness, item] in
            harness.store.foreignItems = [item]
        }

        await #expect(throws: StoreError.duplicateItem) {
            try await harness.commands().run(.set(item))
        }

        #expect(harness.store.foreignItems == [item])
        #expect(harness.store.calls == ["add"])
    }

    @Test func setPreservesAConcurrentWriteDuringInput() async throws {
        let keychain = try TemporaryKeychain()
        let store = keychain.store()
        try store.add(bytes("old"), as: item)
        harness.whileEnteringSecret = { [item] in
            try store.replace(item, with: bytes("other writer"))
        }

        await #expect(throws: StoreError.changed) {
            try await harness.commands(keychain: store).run(.set(item))
        }

        #expect(try store.read(item) == bytes("other writer"))
        #expect(harness.notes.isEmpty)
    }

    @Test func setRefusesAForeignItemBeforeAskingForTheSecret() async {
        harness.store.foreignItems = [item]

        await #expect(throws: StoreError.duplicateItem) {
            try await harness.commands().run(.set(item))
        }

        #expect(harness.secretRequests == 0)
        #expect(harness.store.calls.isEmpty)
    }

    @Test func setLeavesAForeignReplacementAloneWhileEnteringTheValue() async {
        harness.store.secrets[item] = bytes("old")
        harness.whileEnteringSecret = { [harness, item] in
            harness.store.secrets[item] = nil
            harness.store.foreignItems.insert(item)
        }

        await #expect(throws: StoreError.changed) {
            try await harness.commands().run(.set(item))
        }

        #expect(harness.store.foreignItems == [item])
        #expect(!harness.store.calls.contains("add"))
        #expect(harness.notes.isEmpty)
    }

    @Test func deleteRemovesTheItemAndItsRememberedAuthentication() async throws {
        harness.store.secrets[item] = bytes("token")
        harness.records.secrets[AuthCache.recordID(for: item)] = bytes("record")

        try await harness.commands().run(.delete(item))

        #expect(harness.store.secrets.isEmpty)
        #expect(harness.records.secrets.isEmpty)
        #expect(harness.authenticator.reasons.isEmpty)
        #expect(harness.notes.isEmpty)
    }

    @Test func deleteSucceedsWhenOnlyTheRememberedAuthenticationStays() async throws {
        let record = AuthCache.recordID(for: item)
        harness.store.secrets[item] = bytes("token")
        harness.records.secrets[record] = bytes("record")
        harness.records.failingDeletes = [record]

        try await harness.commands().run(.delete(item))

        #expect(harness.store.secrets.isEmpty)
        #expect(harness.notes.count == 1)
        #expect(harness.notes.first?.hasPrefix("could not remove the remembered authentication") == true)
    }

    @Test func deleteOfAMissingItemIsNotFound() async {
        await #expect(throws: StoreError.notFound) {
            try await harness.commands().run(.delete(item))
        }
    }

    @Test func listPrintsOneItemPerLineWithoutAuthentication() async throws {
        harness.store.secrets[item] = bytes("token")
        harness.store.secrets[ItemID(service: "aws", account: "ci")] = bytes("key")

        try await harness.commands().run(.list(service: nil))

        #expect(harness.written == [bytes("aws\tci\nop-token\tsam\n")])
        #expect(harness.authenticator.reasons.isEmpty)
        #expect(!harness.store.calls.contains("read"))
    }

    @Test func listKeepsAnItemWithAHostileNameOnOneLine() async throws {
        harness.store.secrets[ItemID(service: "evil\nforged\trow", account: "\u{1B}[2Jme")] = bytes("x")

        try await harness.commands().run(.list(service: nil))

        #expect(harness.written == [bytes("evil?forged?row\t?[2Jme\n")])
    }

    @Test func handoverCommandRunsTheHandover() async throws {
        try await harness.commands().run(.handover)

        #expect(harness.handovers == 1)
        #expect(harness.authenticator.reasons.isEmpty)
    }

    @Test func emptyPurgeDoesNotAskForConfirmation() async throws {
        harness.confirmPurge = {
            Issue.record("An empty purge must not ask for confirmation")

            return false
        }

        try await harness.commands().run(.purge)

        #expect(harness.notes == ["no secrets stored"])
        #expect(harness.store.calls == ["list"])
    }

    @Test func partialPurgeClearsApprovalsOnlyForRemovedItems() async {
        let blocked = ItemID(service: "aws", account: "ci")
        let blockedRecord = AuthCache.recordID(for: blocked)
        harness.store.secrets = [blocked: [1], item: [2]]
        harness.records.secrets = [blockedRecord: [3], AuthCache.recordID(for: item): [4]]
        harness.store.failingDeletes = [blocked]
        harness.confirmPurge = { true }

        await #expect(throws: PurgeError.incomplete) {
            try await harness.commands().run(.purge)
        }

        #expect(harness.store.secrets == [blocked: [1]])
        #expect(harness.records.secrets == [blockedRecord: [3]])
        #expect(harness.notes.contains { $0.hasPrefix("skipped “aws” (ci)") })
        #expect(harness.notes.contains("removed “op-token” (sam)"))
    }

    @Test func purgeRequiresConfirmationAndUsesOnlyTheListedNames() async throws {
        let later = ItemID(service: "later", account: "sam")
        harness.store.secrets[item] = bytes("token")
        harness.records.secrets[AuthCache.recordID(for: item)] = bytes("cache")

        await #expect(throws: PurgeError.cancelled) {
            try await harness.commands().run(.purge)
        }

        #expect(harness.store.secrets[item] != nil)
        harness.confirmPurge = { [store = harness.store] in
            store.secrets[later] = bytes("new")

            return true
        }
        try await harness.commands().run(.purge)

        #expect(harness.store.secrets == [later: bytes("new")])
        #expect(harness.records.secrets.isEmpty)
        #expect(!harness.store.calls.contains("read"))
    }

    @Test func purgeSkipsAReplacementCreatedDuringConfirmation() async throws {
        let keychain = try TemporaryKeychain()
        let store = keychain.store()
        try store.add(bytes("old"), as: item)
        harness.confirmPurge = { [item] in
            do {
                try store.replace(item, with: bytes("new"))
            } catch {
                Issue.record(error)
            }

            return true
        }

        await #expect(throws: PurgeError.incomplete) {
            try await harness.commands(keychain: store).run(.purge)
        }

        #expect(try store.read(item) == bytes("new"))
        #expect(harness.notes.contains { $0.hasPrefix("skipped ") })
    }

    @Test func purgeSkipsInvalidNamesEvenWhenTheirDisplayMatchesAValidItem() async {
        let invalid = ItemID(service: "a\nb", account: "sam")
        let valid = ItemID(service: "a?b", account: "sam")
        harness.store.secrets = [invalid: [1], valid: [2]]
        harness.confirmPurge = { true }

        await #expect(throws: PurgeError.incomplete) {
            try await harness.commands().run(.purge)
        }

        #expect(harness.store.secrets == [invalid: [1]])
        #expect(harness.store.calls.filter { $0 == "delete" }.count == 1)
        #expect(!harness.notes.contains { $0.contains("\n") })
    }

    @Test func purgeUsesExactOriginalBytesForBothUnicodeSpellings() async throws {
        let keychain = try TemporaryKeychain()
        let store = keychain.store()
        try store.add([1], as: ItemID(service: "café", account: "sam"))
        try store.add([2], as: ItemID(service: "cafe\u{301}", account: "sam"))
        harness.confirmPurge = { true }

        try await harness.commands(keychain: store).run(.purge)

        #expect(try store.list(service: nil).isEmpty)
    }

    // MARK: receive

    @Test func legacyNamesSurviveReceiveAndAllCommandLineOperations() async throws {
        let keychain = try TemporaryKeychain()
        let store = keychain.store()
        let commands = harness.commands(keychain: store)
        let legacy = ItemID(service: "cafe\u{301}", account: "и\u{306}")
        harness.record = HandoverRecord.encode(bytes("old"), for: legacy)

        try await commands.run(.receive)
        try await commands.run(Arguments.parse(["list", "café"], defaultAccount: nil))
        try await commands.run(Arguments.parse(["get", "café", "й"], defaultAccount: nil))
        try await commands.run(Arguments.parse(["set", "café", "й"], defaultAccount: nil))

        #expect(harness.written == [bytes("\(legacy.service)\t\(legacy.account)\n"), bytes("old")])
        #expect(try store.read(legacy) == bytes("typed"))
        #expect(try store.list(service: nil).count == 1)

        try await commands.run(Arguments.parse(["delete", "café", "й"], defaultAccount: nil))

        #expect(try store.list(service: nil).isEmpty)
    }

    @Test func conflictingUnicodeSpellingsRequireManualResolution() async throws {
        let keychain = try TemporaryKeychain()
        let store = keychain.store()
        let commands = harness.commands(keychain: store)
        try store.add(bytes("one"), as: ItemID(service: "cafe\u{301}", account: "sam"))
        try store.add(bytes("two"), as: ItemID(service: "café", account: "sam"))

        for verb in ["get", "set", "delete"] {
            await #expect(throws: StoreError.ambiguousName) {
                try await commands.run(Arguments.parse([verb, "café", "sam"], defaultAccount: nil))
            }
        }

        #expect(harness.authenticator.reasons.isEmpty)
        #expect(harness.secretRequests == 0)
        #expect(try store.list(service: nil).count == 2)
    }

    @Test func receiveCreatesTheItemWithoutAuthentication() async throws {
        harness.record = HandoverRecord.encode([0x00, 0xFF, 0x0A], for: item)

        try await harness.commands().run(.receive)

        #expect(harness.store.secrets[item] == [0x00, 0xFF, 0x0A])
        #expect(harness.store.calls == ["add"])
        #expect(harness.authenticator.reasons.isEmpty)
        #expect(harness.written.isEmpty)
    }

    @Test func receivedItemCanBeRolledBackOnlyByItsTransfer() async throws {
        let keychain = try TemporaryKeychain()
        let store = keychain.store()
        let transfer = UUID()
        harness.record = HandoverRecord.encode(bytes("token"), for: item, transfer: transfer)

        try await harness.commands(keychain: store).run(.receive)
        try store.deleteIfPresent(item, transfer: UUID())
        #expect(try store.read(item) == bytes("token"))

        try store.delete(item, transfer: transfer)
        #expect(try store.state(of: item) == .absent)
    }

    @Test func receiveNeverWritesIntoAnItemThatExists() async {
        harness.record = HandoverRecord.encode(bytes("handed over"), for: item)
        harness.store.secrets[item] = bytes("someone's item")

        await #expect(throws: StoreError.duplicateItem) {
            try await harness.commands().run(.receive)
        }

        #expect(harness.store.secrets[item] == bytes("someone's item"))
        #expect(harness.store.calls == ["add"])
    }

    @Test func receiveRefusesWhenAnUnmarkedItemIsInPlace() async {
        harness.record = HandoverRecord.encode(bytes("handed over"), for: item)
        harness.store.foreignItems = [item]

        await #expect(throws: StoreError.duplicateItem) {
            try await harness.commands().run(.receive)
        }

        #expect(harness.store.secrets.isEmpty)
    }

    @Test func receiveRefusesAMalformedRecord() async {
        harness.record = [0, 0, 0, 9, 0x61]

        await #expect(throws: HandoverError.self) {
            try await harness.commands().run(.receive)
        }

        #expect(harness.store.calls.isEmpty)
    }

    // MARK: reused authentication

    @Test func disabledCacheIsNeitherReadNorWritten() async throws {
        harness.store.secrets[item] = bytes("token")

        try await harness.commands(window: 0).run(.get(item, useCache: true))
        try await harness.commands(window: 0).run(.get(item, useCache: true))

        #expect(harness.records.calls.isEmpty)
        #expect(harness.authenticator.reasons.count == 2)
    }

    @Test func secondReadWithinTheWindowSkipsAuthentication() async throws {
        harness.store.secrets[item] = bytes("token")
        let commands = harness.commands(window: 60)

        try await commands.run(.get(item, useCache: true))
        harness.clock += 30
        try await commands.run(.get(item, useCache: true))

        #expect(harness.authenticator.reasons.count == 1)
        #expect(harness.written == [bytes("token"), bytes("token")])
        #expect(harness.notes == ["authentication reused from 30 s ago"])
    }

    @Test func promptSaysWhenTheAuthenticationWillBeReused() async throws {
        harness.store.secrets[item] = bytes("token")

        try await harness.commands(window: 300).run(.get(item, useCache: true))
        try await harness.commands(window: 300, session: nil).run(.get(item, useCache: true))
        try await harness.commands(window: 0).run(.get(item, useCache: false))

        let reuseNotice = "let this terminal read it again for 5 minutes"

        #expect(harness.authenticator.reasons.map { $0.contains(reuseNotice) } == [true, false, false])
    }

    @Test func readAfterTheWindowAuthenticatesAgain() async throws {
        harness.store.secrets[item] = bytes("token")
        let commands = harness.commands(window: 60)

        try await commands.run(.get(item, useCache: true))
        harness.clock += 61
        try await commands.run(.get(item, useCache: true))

        #expect(harness.authenticator.reasons.count == 2)
    }

    @Test(arguments: [true, false])
    func approvalThatExpiresDuringTheReadCannotReleaseTheSecret(finalCheck: Bool) async throws {
        harness.store.secrets[item] = bytes("token")
        let commands = harness.commands(window: 60)
        try await commands.run(.get(item, useCache: true))
        let delay: () -> Void = { [weak harness] in harness?.clock += 60.125 }

        if finalCheck {
            harness.store.afterPresenceCheck = delay
        } else {
            harness.store.afterReading = delay
        }

        harness.authenticator.error = AuthenticationError(message: "denied")

        await #expect(throws: AuthenticationError(message: "denied")) {
            try await commands.run(.get(item, useCache: true))
        }

        #expect(harness.written == [bytes("token")])
        #expect(harness.notes.isEmpty)
    }

    @Test(arguments: [("original", false), ("replacement", false), ("replacement", true), (nil, true)])
    func getRejectsReplacementDuringConfirmation(value: String?, sameID: Bool) async throws {
        let keychain = try TemporaryKeychain()
        let store = keychain.store()
        let commands = harness.commands(window: 60, keychain: store)
        let generation = value == nil ? nil : UUID()
        try keychain.addSecret(item, value: "original", generation: generation)
        harness.authenticator.onConfirmation = { [item] in
            try store.delete(item)
            try keychain.addSecret(item, value: value ?? "original", generation: sameID ? generation : UUID())
        }

        await #expect(throws: StoreError.changed) {
            try await commands.run(.get(item, useCache: true))
        }

        #expect(harness.written.isEmpty)
        #expect(harness.records.secrets.isEmpty)
        harness.authenticator.onConfirmation = {}
        try await commands.run(.get(item, useCache: true))
        #expect(harness.authenticator.reasons.count == 2)
        #expect(harness.written == [bytes(value ?? "original")])
    }

    @Test func aDelayedWriteCannotApproveAnIdenticalReplacement() async throws {
        let keychain = try TemporaryKeychain()
        let store = keychain.store()
        let commands = harness.commands(window: 60, keychain: store)
        try store.add(bytes("token"), as: item)
        harness.whileWriting = { [item] in
            try store.replace(item, with: bytes("token"))
        }

        try await commands.run(.get(item, useCache: true))
        #expect(harness.records.secrets.isEmpty)
        harness.whileWriting = {}
        try await commands.run(.get(item, useCache: true))
        try await commands.run(.get(item, useCache: true))

        #expect(harness.authenticator.reasons.count == 2)
    }

    @Test func reuseDoesNotExtendTheWindow() async throws {
        harness.store.secrets[item] = bytes("token")
        let commands = harness.commands(window: 60)

        try await commands.run(.get(item, useCache: true))
        harness.clock += 30
        try await commands.run(.get(item, useCache: true))
        harness.clock += 31
        try await commands.run(.get(item, useCache: true))

        #expect(harness.authenticator.reasons.count == 2)
        #expect(harness.records.calls.filter { $0 == "add" }.count == 2)
    }

    @Test func aSlowOutputDoesNotPostponeTheWindow() async throws {
        harness.store.secrets[item] = bytes("token")
        harness.writeDelay = 120
        let commands = harness.commands(window: 60)

        try await commands.run(.get(item, useCache: true))
        try await commands.run(.get(item, useCache: true))

        #expect(harness.authenticator.reasons.count == 2)
        #expect(harness.records.secrets.isEmpty)
    }

    @Test func cacheNameConflictOnlyWarnsAndPreservesTheOtherItem() async throws {
        let id = AuthCache.recordID(for: item)
        harness.store.secrets[item] = bytes("token")
        harness.records.foreignItems = [id]

        try await harness.commands(window: 60).run(.get(item, useCache: true))

        #expect(harness.written == [bytes("token")])
        #expect(harness.records.foreignItems == [id])
        #expect(harness.notes == ["could not remember the authentication because the cache name is already in use"])
    }

    @Test func changedSecretInvalidatesTheRememberedAuthentication() async throws {
        harness.store.secrets[item] = bytes("token")
        let commands = harness.commands(window: 60)

        try await commands.run(.get(item, useCache: true))
        harness.store.secrets[item] = bytes("replaced by someone")
        try await commands.run(.get(item, useCache: true))

        #expect(harness.authenticator.reasons.count == 2)
    }

    @Test func otherSessionAuthenticatesAgain() async throws {
        harness.store.secrets[item] = bytes("token")
        let otherTab = SessionScope(sessionID: 200, leaderStartedAt: 2_000, terminal: 8)

        try await harness.commands(window: 60).run(.get(item, useCache: true))
        try await harness.commands(window: 60, session: otherTab).run(.get(item, useCache: true))

        #expect(harness.authenticator.reasons.count == 2)
    }

    @Test func processWithoutATerminalNeverUsesTheCache() async throws {
        harness.store.secrets[item] = bytes("token")
        let commands = harness.commands(window: 60, session: nil)

        try await commands.run(.get(item, useCache: true))
        try await commands.run(.get(item, useCache: true))

        #expect(harness.authenticator.reasons.count == 2)
        #expect(harness.records.calls.isEmpty)
    }

    @Test func noCacheOptionAuthenticatesAndStartsANewWindow() async throws {
        harness.store.secrets[item] = bytes("token")
        let commands = harness.commands(window: 60)

        try await commands.run(.get(item, useCache: true))
        harness.clock += 30
        try await commands.run(.get(item, useCache: false))
        harness.clock += 31
        try await commands.run(.get(item, useCache: true))

        #expect(harness.authenticator.reasons.count == 2)
        #expect(harness.notes == ["authentication reused from 31 s ago"])
    }

    @Test func failureToRememberDoesNotFailTheRead() async throws {
        harness.store.secrets[item] = bytes("token")
        harness.records.failingAdds = [AuthCache.recordID(for: item)]

        try await harness.commands(window: 60).run(.get(item, useCache: true))

        #expect(harness.written == [bytes("token")])
        #expect(harness.notes.count == 1)
    }
}
