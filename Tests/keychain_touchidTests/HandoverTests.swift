import Foundation
import Security
import Testing
@testable import keychain_touchid

/// Stands in for the new build. Like the real one, it only creates an item and refuses when one is in place.
private final class FakeSuccessor: Successor {
    var verificationError: HandoverError?
    /// How many more times storing an item fails before it works.
    var failuresLeft: [ItemID: Int] = [:]
    /// Runs just before every attempt, as a process racing the hand-over would.
    var beforeStoring: (ItemID) throws -> Void = { _ in }
    private(set) var attempts: [ItemID: Int] = [:]
    private let keychain: FakeStore

    init(keychain: FakeStore) {
        self.keychain = keychain
    }

    func verify() throws {
        if let verificationError {
            throw verificationError
        }
    }

    func store(_ secret: [UInt8], as item: ItemID, transfer: UUID) throws {
        attempts[item, default: 0] += 1
        try beforeStoring(item)

        if let left = failuresLeft[item], left > 0 {
            failuresLeft[item] = left - 1

            throw HandoverError(message: "refused")
        }

        // The build that handed the item over can no longer read it.
        try keychain.add(secret, as: item, transfer: transfer)
        keychain.unreadable.insert(item)
    }
}

@Suite struct HandoverTests {
    private final class Notes {
        var lines: [String] = []
    }

    private let first = ItemID(service: "aws", account: "ci")
    private let second = ItemID(service: "op-token", account: "sam")
    private let original: [ItemID: [UInt8]]
    private let keychain = FakeStore()
    private let authenticator = FakeAuthenticator()
    private let successor: FakeSuccessor
    private let notes = Notes()

    init() {
        original = [first: [0x00, 0xFF, 0x0D], second: bytes("token")]
        successor = FakeSuccessor(keychain: keychain)
        keychain.secrets = original
    }

    private var handover: Handover {
        Handover(
            store: keychain,
            authenticator: authenticator,
            requester: Requester(name: "make", origin: .application("Terminal")),
            successor: successor,
            output: Output(write: { _ in }, note: { [notes] in notes.lines.append($0) }, isTerminal: false)
        )
    }

    // MARK: the ordinary update

    @Test func everySecretMovesToTheSuccessorUnchanged() async throws {
        try await handover.run()

        #expect(keychain.secrets == original)
        #expect(keychain.unreadable == [first, second])
        #expect(notes.lines == ["handed over 2 of 2 secrets to the new build"])
    }

    @Test func oneAuthenticationCoversAllSecretsAndSaysSo() async throws {
        try await handover.run()

        #expect(
            authenticator.reasons == [
                "hand its 2 secrets over to the new build that is being installed, "
                    + "at the request of make, running in Terminal"
            ])
    }

    @Test func nothingHappensWithoutSecrets() async throws {
        keychain.secrets = [:]
        successor.verificationError = HandoverError(message: "missing")

        try await handover.run()

        #expect(authenticator.reasons.isEmpty)
        #expect(notes.lines == ["no secrets to hand over"])
    }

    // MARK: stopping before anything is read

    @Test func untrustedSuccessorStopsBeforeAuthentication() async {
        successor.verificationError = HandoverError(message: "must be owned by user id 0")

        await #expect(throws: HandoverError(message: "must be owned by user id 0")) {
            try await handover.run()
        }

        #expect(authenticator.reasons.isEmpty)
        #expect(!keychain.calls.contains("read"))
    }

    @Test func lockedKeychainStopsTheUpdateInsteadOfSkippingEverything() async {
        keychain.locked = true
        keychain.unreadable = [first, second]

        await #expect(throws: HandoverError.self) {
            try await handover.run()
        }

        #expect(authenticator.reasons.isEmpty)
        #expect(!keychain.calls.contains("read"))
        #expect(keychain.secrets == original)
    }

    @Test func refusedAuthenticationLeavesEverythingInPlace() async {
        authenticator.error = AuthenticationError(message: "denied")

        await #expect(throws: AuthenticationError(message: "denied")) {
            try await handover.run()
        }

        #expect(keychain.secrets == original)
        #expect(keychain.unreadable.isEmpty)
        #expect(!keychain.calls.contains("read"))
    }

    @Test func lockingDuringConfirmationStopsTheUpdate() async {
        authenticator.onConfirmation = { [keychain] in
            keychain.locked = true
            keychain.readError = .accessDenied
        }

        await #expect(throws: HandoverError.self) {
            try await handover.run()
        }

        #expect(!keychain.calls.contains("delete"))
        #expect(keychain.secrets == original)
    }

    @Test func lockingAfterReadStopsBeforeDeletion() async {
        keychain.afterReading = { [weak keychain] in
            keychain?.locked = true
        }

        await #expect(throws: HandoverError.self) {
            try await handover.run()
        }

        #expect(!keychain.calls.contains("delete"))
        #expect(keychain.secrets == original)
    }

    @Test func accessDeniedWhenTheKeychainLocksIsNotSkippedAsUntrusted() async {
        keychain.readError = .accessDenied
        keychain.afterReading = { [weak keychain] in
            keychain?.locked = true
        }

        await #expect(throws: HandoverError.self) {
            try await handover.run()
        }

        #expect(keychain.secrets == original)
        #expect(notes.lines.isEmpty)
    }

    @Test func aLockAfterDeletionLeavesARecoverableCopy() async throws {
        keychain.secrets = [first: try #require(original[first])]
        successor.beforeStoring = { [keychain] _ in
            keychain.locked = true
        }

        await #expect(throws: HandoverError.self) {
            try await handover.run()
        }

        keychain.locked = false
        let recovery = try #require(keychain.secrets.keys.first { $0.service.hasPrefix("keytap-recovered-") })

        #expect(try keychain.read(recovery) == original[first])
        #expect(notes.lines.contains { $0.contains(recovery.service) })
        #expect(!notes.lines.contains { $0.hasPrefix("handed over") })
    }

    @Test func identicalReplacementAfterReadingIsLeftAlone() async throws {
        let value = try #require(original[first])
        keychain.afterReading = { [weak keychain, first] in
            do {
                try keychain?.replace(first, with: value)
            } catch {
                Issue.record(error)
            }
        }

        await #expect(throws: StoreError.changed) {
            try await handover.run()
        }

        keychain.afterReading = {}
        #expect(try keychain.readItem(first).generation != nil)
        #expect(keychain.secrets == original)
        #expect(successor.attempts.isEmpty)
    }

    // MARK: secrets that stay

    @Test func secretThisBuildMayNotReadIsLeftAlone() async throws {
        keychain.unreadable = [first]

        try await handover.run()

        #expect(successor.attempts == [second: 1])
        #expect(keychain.secrets == original)
        #expect(notes.lines.first == "handed over 1 of 2 secrets to the new build")
        #expect(notes.lines.last?.hasSuffix(": “aws” (ci)") == true)
    }

    @Test func itemWithANameTheToolWouldNotStoreIsLeftAloneAndShownSafely() async throws {
        let hostile = ItemID(service: "evil\n\u{1B}[2J", account: "x")
        keychain.secrets[hostile] = bytes("planted")

        try await handover.run()

        #expect(successor.attempts[hostile] == nil)
        #expect(keychain.secrets[hostile] == bytes("planted"))
        #expect(notes.lines.last?.hasSuffix(": “evil??[2J” (x)") == true)
    }

    // MARK: an item planted during the hand-over

    @Test func markedConflictPreservesBothValuesAndStopsRetrying() async throws {
        successor.beforeStoring = { [keychain, second] item in
            if item == second {
                keychain.secrets[second] = bytes("new value")
            }
        }

        await #expect(throws: StoreError.duplicateItem) {
            try await handover.run()
        }

        let recovery = try #require(keychain.secrets.keys.first { $0.service.hasPrefix("keytap-recovered-") })

        #expect(successor.attempts[second] == 1)
        #expect(keychain.secrets[first] == original[first])
        #expect(keychain.secrets[second] == bytes("new value"))
        #expect(keychain.secrets[recovery] == original[second])
    }

    @Test func foreignConflictPreservesBothItemsAndReportsTheRecoveryName() async throws {
        var planted = false
        successor.beforeStoring = { [keychain, first] item in
            guard item == first, !planted else {
                return
            }

            planted = true
            keychain.foreignItems.insert(first)
        }

        await #expect(throws: StoreError.duplicateItem) {
            try await handover.run()
        }

        let recovered = try #require(keychain.secrets.keys.first { $0.service.hasPrefix("keytap-recovered-") })

        #expect(keychain.foreignItems == [first])
        #expect(keychain.secrets[recovered] == original[first])
        #expect(keychain.secrets[second] == original[second])
        #expect(notes.lines.first?.contains(recovered.service) == true)
    }

    @Test func rollbackDoesNotRecreateAnItemDeletedAfterSuccessfulTransfer() async throws {
        successor.failuresLeft[second] = .max
        successor.beforeStoring = { [keychain, first, second] item in
            if item == second && keychain.unreadable.contains(first) {
                try keychain.delete(first)
            }
        }

        await #expect(throws: HandoverError(message: "refused")) {
            try await handover.run()
        }

        #expect(try keychain.state(of: first) == .absent)
        #expect(keychain.secrets[second] == original[second])
        #expect(notes.lines.contains { $0.contains("aws") && $0.contains("changed") })
        #expect(!notes.lines.contains { $0.contains("every secret is back") })
    }

    @Test func rollbackLeavesAConcurrentReplacementOfAnEarlierItemAlone() async throws {
        successor.failuresLeft[second] = .max
        successor.beforeStoring = { [keychain, first, second] item in
            if item == second && keychain.unreadable.contains(first) {
                try keychain.replace(first, with: bytes("new value"))
            }
        }

        await #expect(throws: HandoverError(message: "refused")) {
            try await handover.run()
        }

        let recovery = try #require(keychain.secrets.keys.first { $0.service.hasPrefix("keytap-recovered-") })

        #expect(keychain.secrets[first] == bytes("new value"))
        #expect(keychain.secrets[recovery] == original[first])
        #expect(keychain.secrets[second] == original[second])
    }

    // MARK: rollback

    @Test func failedBackupDoesNotRemoveTheOriginal() async {
        keychain.beforeAdding = { [weak keychain] item in
            keychain?.failingAdds.insert(item)
        }

        await #expect(throws: StoreError.unexpected(errSecIO)) {
            try await handover.run()
        }

        #expect(keychain.secrets == original)
        #expect(!keychain.calls.contains("delete"))
        #expect(successor.attempts.isEmpty)
    }

    @Test func cleanupFailureReportsTheCopyWithoutUndoingASuccessfulTransfer() async throws {
        keychain.beforeAdding = { [weak keychain, first] item in
            if item.account == first.account && item.service.hasPrefix("keytap-recovered-") {
                keychain?.failingDeletes.insert(item)
            }
        }

        try await handover.run()
        let recovery = try #require(keychain.failingDeletes.first)

        #expect(keychain.unreadable == [first, second])
        #expect(keychain.secrets[recovery] == original[first])
        #expect(notes.lines.first?.contains(recovery.service) == true)
    }

    @Test func failedDeletionRollsBackOnlyTheItemsAlreadyRemoved() async {
        keychain.failingDeletes = [second]
        keychain.failingAdds = [second]

        await #expect(throws: StoreError.unexpected(errSecIO)) {
            try await handover.run()
        }

        #expect(keychain.secrets == original)
        #expect(keychain.unreadable.isEmpty)
        #expect(successor.attempts == [first: 1])
    }

    @Test func failureOnALaterSecretTakesBackTheEarlierOnes() async {
        successor.failuresLeft = [second: .max]

        await #expect(throws: HandoverError(message: "refused")) {
            try await handover.run()
        }

        #expect(successor.attempts == [first: 1, second: 3])
        #expect(keychain.secrets == original)
        #expect(keychain.unreadable.isEmpty)
        #expect(notes.lines == ["the hand-over was undone; every secret is back with this build"])
    }

    @Test func readFailureOnALaterSecretTakesBackTheEarlierOnes() async {
        successor.beforeStoring = { [keychain, second] _ in
            // The second secret disappears after the listing, while the first is being handed over.
            keychain.secrets[second] = nil
        }

        await #expect(throws: StoreError.notFound) {
            try await handover.run()
        }

        #expect(successor.attempts == [first: 1])
        #expect(keychain.secrets[first] == original[first])
        #expect(keychain.unreadable.isEmpty)
    }

    @Test func passingFailureOfTheSuccessorIsRetried() async throws {
        successor.failuresLeft = [first: 1]

        try await handover.run()

        #expect(successor.attempts == [first: 2, second: 1])
        #expect(keychain.unreadable == [first, second])
    }

    @Test func failedRestorationLeavesTheBackupReadableAndReportsItsName() async throws {
        successor.failuresLeft = [second: .max]
        successor.beforeStoring = { [keychain, first, second] item in
            if item == second {
                keychain.failingAdds = [first]
            }
        }

        let error = try await #require(throws: HandoverError.self) {
            try await handover.run()
        }

        let recovery = try #require(keychain.secrets.keys.first { $0.service.hasPrefix("keytap-recovered-") })

        #expect(error.message.contains("refused"))
        #expect(try keychain.read(recovery) == original[first])
        #expect(keychain.secrets[second] == bytes("token"))
        #expect(notes.lines.contains { $0.contains(recovery.service) })

        keychain.failingAdds = []
        successor.failuresLeft = [:]
        successor.beforeStoring = { _ in }
        notes.lines = []
        try await handover.run()

        #expect(successor.attempts[recovery] == nil)
        #expect(try keychain.read(recovery) == original[first])
        #expect(keychain.unreadable == [second])
        #expect(notes.lines.contains { $0.contains(recovery.service) })
    }
}

@Suite struct HandoverRecordTests {
    private let secret: [UInt8] = [0x00, 0xFF, 0x0D, 0x0A]

    @Test func roundTripKeepsEveryByte() throws {
        let item = ItemID(service: "op-token", account: "sam")
        let decoded = try HandoverRecord.decode(HandoverRecord.encode(secret, for: item))

        #expect(decoded.item == item)
        #expect(decoded.secret == secret)
    }

    @Test(arguments: ["caf\u{E9}", "cafe\u{301}", "\u{439}\u{457}", "\u{D55C}"])
    func namesKeepTheirExactSpelling(name: String) throws {
        let decoded = try HandoverRecord.decode(
            HandoverRecord.encode(secret, for: ItemID(service: name, account: name)))

        // Swift compares strings by meaning; the Keychain compares bytes, so the bytes are what must match.
        #expect(Array(decoded.item.service.utf8) == Array(name.utf8))
        #expect(Array(decoded.item.account.utf8) == Array(name.utf8))
    }

    @Test func invalidTransferTagOrExtraFieldIsRejected() {
        let item = ItemID(service: "a", account: "b")
        let legacy = HandoverRecord.encode(secret, for: item)
        let current = HandoverRecord.encode(secret, for: item, transfer: UUID())

        #expect(throws: HandoverError.self) { try HandoverRecord.decode(legacy + [0, 0, 0, 1, 0]) }
        #expect(throws: HandoverError.self) { try HandoverRecord.decode(current + [0, 0, 0, 0]) }
    }

    @Test func encodingIsThreeLengthPrefixedFields() {
        let encoded = HandoverRecord.encode([0x41], for: ItemID(service: "ab", account: "c"))

        #expect(encoded == [0, 0, 0, 2, 0x61, 0x62, 0, 0, 0, 1, 0x63, 0, 0, 0, 1, 0x41])
    }

    @Test func largestSecretAndLongestNamesFit() throws {
        let name = String(repeating: "\u{1F642}", count: Arguments.maxNameLength)
        let largest = [UInt8](repeating: 0x61, count: SecretInput.maxPipedBytes)
        let encoded = HandoverRecord.encode(largest, for: ItemID(service: name, account: name), transfer: UUID())

        #expect(encoded.count == HandoverRecord.maxEncodedSize)
        #expect(try HandoverRecord.decode(encoded).secret == largest)
    }

    @Test(
        arguments: [
            [],
            [0, 0, 0, 2, 0x61],
            [0, 0, 0, 1, 0x61, 0, 0, 0, 1, 0x62],
            [0, 0, 0, 1, 0x61, 0, 0, 0, 1, 0x62, 0, 0, 0, 1, 0x63, 0x64],
            [0, 0, 0, 1, 0x61, 0, 0, 0, 1, 0x62, 0, 0, 0, 0],
            [0, 0, 0, 1, 0xFF, 0, 0, 0, 1, 0x62, 0, 0, 0, 1, 0x63],
            [0, 0, 0, 0, 0, 0, 0, 1, 0x62, 0, 0, 0, 1, 0x63],
            [0, 0, 0, 1, 0x0A, 0, 0, 0, 1, 0x62, 0, 0, 0, 1, 0x63],
            [0xFF, 0xFF, 0xFF, 0xFF, 0x61],
        ] as [[UInt8]])
    func malformedRecordIsRefused(bytes: [UInt8]) {
        #expect(throws: (any Error).self) {
            try HandoverRecord.decode(bytes)
        }
    }

    @Test func oversizedSecretIsRefused() {
        let tooLarge = [UInt8](repeating: 0x61, count: SecretInput.maxPipedBytes + 1)

        #expect(throws: HandoverError.self) {
            try HandoverRecord.decode(HandoverRecord.encode(tooLarge, for: ItemID(service: "a", account: "b")))
        }
    }
}

@Suite struct InstalledSuccessorTests {
    private let item = ItemID(service: "caf\u{E9}", account: "\u{439}\u{457}")
    private let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("keychain-touchid-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
    }

    private func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// A stand-in for the new build: records how it was called and what it was fed.
    private func successor(script body: String? = nil, permissions: Int = 0o755) throws -> InstalledSuccessor {
        let path = directory.appendingPathComponent("successor").path
        let script =
            body ?? """
                #!/bin/sh
                printf '%s\\n' "$@" > "\(directory.path)/arguments"
                cat > "\(directory.path)/input"
                """
        try Data(script.utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: path)

        return InstalledSuccessor(path: path, trust: .temporary())
    }

    private func recorded(_ name: String) throws -> [UInt8] {
        [UInt8](try Data(contentsOf: directory.appendingPathComponent(name)))
    }

    @Test func recordIsPipedToTheReceiveCommandWithNamesByteForByte() throws {
        defer {
            cleanUp()
        }

        let transfer = UUID()
        try successor().store([0x00, 0xFF, 0x0D], as: item, transfer: transfer)

        let received = try HandoverRecord.decode(try recorded("input"))

        #expect(received.transfer == transfer)
        #expect(try recorded("arguments") == bytes("receive\n"))
        #expect(Array(received.item.service.utf8) == [0x63, 0x61, 0x66, 0xC3, 0xA9])
        #expect(Array(received.item.account.utf8) == [0xD0, 0xB9, 0xD1, 0x97])
        #expect(received.secret == [0x00, 0xFF, 0x0D])
    }

    @Test func failureOfTheSuccessorIsAnError() throws {
        defer {
            cleanUp()
        }

        let failing = try successor(script: "#!/bin/sh\ncat > /dev/null\nexit 1\n")

        #expect(throws: HandoverError.self) {
            try failing.store(bytes("token"), as: item, transfer: UUID())
        }
    }

    @Test func successorThatCannotBeStartedIsAnError() throws {
        defer {
            cleanUp()
        }

        let notExecutable = try successor(permissions: 0o644)

        let error = try #require(throws: HandoverError.self) {
            try notExecutable.verify()
        }

        #expect(error.message.contains("executable"))

        #expect(throws: HandoverError.self) {
            try notExecutable.store(bytes("token"), as: item, transfer: UUID())
        }
    }

    @Test func successorThatExitsWithoutReadingIsAnErrorNotACrash() throws {
        defer {
            cleanUp()
        }

        let impatient = try successor(script: "#!/bin/sh\nexit 3\n")
        let largest = [UInt8](repeating: 0x61, count: SecretInput.maxPipedBytes)

        #expect(throws: HandoverError.self) {
            try impatient.store(largest, as: item, transfer: UUID())
        }
    }

    @Test func rejectsAnUnsignedExecutable() throws {
        defer {
            cleanUp()
        }

        let unsigned = try successor()
        let error = try #require(throws: HandoverError.self) {
            try unsigned.verify()
        }

        #expect(error.message.contains("signature"))
    }

    @Test(arguments: [true, false])
    func requiresHardenedRuntimeOnASignedExecutable(hardened: Bool) throws {
        defer { cleanUp() }

        let path = directory.appendingPathComponent("successor").path
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: path)
        let signer = Process()
        signer.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        let options = hardened ? ["--options", "runtime"] : []
        signer.arguments = ["--force", "--sign", "-"] + options + [path]
        try signer.run()
        signer.waitUntilExit()
        try #require(signer.terminationStatus == 0)
        let signed = InstalledSuccessor(path: path, trust: .temporary())

        if hardened {
            try signed.verify()
        } else {
            let error = try #require(throws: HandoverError.self) {
                try signed.verify()
            }

            #expect(error.message.contains("hardened runtime"))
        }
    }

    @Test func rejectsASuccessorOthersCanWrite() throws {
        defer {
            cleanUp()
        }

        let writable = try successor(permissions: 0o777)

        let error = try #require(throws: HandoverError.self) {
            try writable.verify()
        }

        #expect(error.message.hasPrefix("\(writable.path) must be owned"))
    }

    @Test func rejectsASuccessorOwnedBySomeoneElse() throws {
        defer {
            cleanUp()
        }

        let path = try successor().path

        let trust = RootOwned(root: directory.path, owner: getuid() + 1)
        let error = try #require(throws: HandoverError.self) {
            try InstalledSuccessor(path: path, trust: trust).verify()
        }

        #expect(error.message.hasPrefix("\(path) must be owned"))
    }

    @Test func rejectsADirectoryOthersCanWrite() throws {
        defer {
            cleanUp()
        }

        let present = try successor()
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: directory.path)

        let error = try #require(throws: HandoverError.self) {
            try present.verify()
        }

        #expect(error.message.hasPrefix("\(directory.path) must be owned"))
    }

    @Test func rejectsASymbolicLinkAndAMissingSuccessor() throws {
        defer {
            cleanUp()
        }

        let target = try successor().path
        let link = directory.appendingPathComponent("link").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)

        let error = try #require(throws: HandoverError.self) {
            try InstalledSuccessor(path: link, trust: .temporary()).verify()
        }

        #expect(error.message.hasPrefix("cannot open \(link)"))

        #expect(throws: HandoverError.self) {
            try InstalledSuccessor(path: directory.appendingPathComponent("absent").path, trust: .temporary())
                .verify()
        }
    }
}

@Suite struct HandoverRecordRandomInputTests {
    @Test func anyRecordSurvivesTheRoundTrip() throws {
        var random = RandomInput()

        for _ in 0..<RandomInput.iterations {
            let item = ItemID(service: random.safeText(scalars: 1...40), account: random.safeText(scalars: 1...40))
            let secret = [0x01] + random.bytes(upTo: 4096)
            let decoded = try HandoverRecord.decode(HandoverRecord.encode(secret, for: item))

            try #require(decoded.item == item && decoded.secret == secret, "seed \(random.seed)")
        }
    }

    @Test func damagedRecordsAreRefusedOrStillValid() throws {
        var random = RandomInput()

        for _ in 0..<RandomInput.iterations {
            let bytes = damagedRecord(&random)

            do {
                let decoded = try HandoverRecord.decode(bytes)

                try #require(
                    (try? Arguments.item(service: decoded.item.service, account: decoded.item.account)) != nil,
                    "seed \(random.seed)"
                )
                try #require((1...SecretInput.maxPipedBytes).contains(decoded.secret.count), "seed \(random.seed)")
            } catch is HandoverError {
                continue
            }
        }
    }

    private func damagedRecord(_ random: inout RandomInput) -> [UInt8] {
        let item = ItemID(service: random.text(upTo: 20), account: random.text(upTo: 20))
        let record = HandoverRecord.encode(random.bytes(upTo: 64), for: item)
        let position = random.int(in: 0...record.count)
        let fullLength: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF]

        switch random.int(in: 0...4) {
        case 0:
            return random.bytes(upTo: 200)
        case 1:
            return Array(record.prefix(position))
        case 2:
            return record + random.bytes(upTo: 8)
        case 3:
            return Array(record.prefix(position)) + fullLength + Array(record.dropFirst(position + fullLength.count))
        default:
            return record.enumerated().map { index, byte in index == position ? ~byte : byte }
        }
    }
}
