import Foundation
import Testing
@testable import keychain_touchid

@Suite(.serialized) struct AuthCacheTests {
    private static let start = Date(timeIntervalSince1970: 1_000_000)
    private static let session = SessionScope(sessionID: 100, leaderStartedAt: 1_000, terminal: 7)

    private let item = ItemID(service: "kt-test", account: "sam")
    private let secret = bytes("token")
    private let keychain: TemporaryKeychain
    private let records: KeychainStore
    private let original: ListedItem

    init() throws {
        keychain = try TemporaryKeychain()
        records = keychain.store(marker: AuthCache.marker)
        let store = keychain.store()
        try store.add(secret, as: item)
        original = try store.capture(item)
    }

    private func cache(
        window: Int = 60,
        policy: AuthPolicy = .any,
        session: SessionScope? = AuthCacheTests.session,
        after seconds: TimeInterval = 0
    ) -> AuthCache {
        AuthCache(records: records, window: window, policy: policy, session: session, now: { Self.start + seconds })
    }

    @Test func freshRecordCoversTheSecretItWasMadeFor() throws {
        try cache().remember(secret, for: original, authenticatedAt: Self.start)

        let record = try #require(cache(after: 30).freshRecord(for: item))

        #expect(AuthCache.covers(record, secret: secret))
        #expect(cache(after: 30).age(of: record) == 30)
    }

    @Test func recordIsValidUpToTheEndOfTheWindow() throws {
        try cache().remember(secret, for: original, authenticatedAt: Self.start)

        #expect(cache(after: 60).freshRecord(for: item) != nil)
        #expect(cache(after: 61).freshRecord(for: item) == nil)
    }

    @Test func recordFromTheFutureIsIgnored() throws {
        try cache().remember(secret, for: original, authenticatedAt: Self.start)

        #expect(cache(after: -1).freshRecord(for: item) == nil)
    }

    @Test func aFractionOfASecondCountsAtBothEndsOfTheWindow() throws {
        try cache(window: 1, after: 0.25).remember(secret, for: original, authenticatedAt: Self.start + 0.25)

        #expect(cache(window: 1, after: 0.125).freshRecord(for: item) == nil)
        #expect(cache(window: 1, after: 1.25).freshRecord(for: item) != nil)
        #expect(cache(window: 1, after: 1.375).freshRecord(for: item) == nil)
    }

    @Test func aLongerWindowCannotReviveAnExpiredApproval() throws {
        try cache().remember(secret, for: original, authenticatedAt: Self.start)

        #expect(cache(window: 300, after: 120).freshRecord(for: item) == nil)
    }

    @Test func changedPolicyAndOldRecordFormatsRequireFreshApproval() throws {
        try cache().remember(secret, for: original, authenticatedAt: Self.start)

        #expect(cache(policy: .biometry).freshRecord(for: item) == nil)

        let id = AuthCache.recordID(for: item)
        let oldRecord = """
            {"createdAt":1000000,"session":{"sessionID":100,"leaderStartedAt":1000,"terminal":7},"secretHash":""}
            """
        try cache().forget(item)
        try records.add(bytes(oldRecord), as: id)

        #expect(cache().freshRecord(for: item) == nil)
    }

    @Test func rememberingNeverRemovesAnUnrelatedItem() throws {
        let id = AuthCache.recordID(for: item)
        try keychain.addForeignItem(id)

        #expect(throws: StoreError.duplicateItem) {
            try cache().remember(secret, for: original, authenticatedAt: Self.start)
        }

        #expect(try records.state(of: id) == .foreign)
    }

    @Test func recordFromAnotherSessionIsIgnored() throws {
        try cache().remember(secret, for: original, authenticatedAt: Self.start)

        let otherTab = SessionScope(sessionID: 200, leaderStartedAt: 2_000, terminal: 8)

        #expect(cache(session: otherTab).freshRecord(for: item) == nil)
        #expect(cache(session: nil).freshRecord(for: item) == nil)
    }

    @Test func recordDoesNotCoverADifferentSecret() throws {
        try cache().remember(secret, for: original, authenticatedAt: Self.start)

        let record = try #require(cache().freshRecord(for: item))

        #expect(!AuthCache.covers(record, secret: bytes("another token")))
    }

    @Test func malformedRecordIsIgnored() throws {
        try records.add(bytes("{\"createdAt\": \"now\"}"), as: AuthCache.recordID(for: item))

        #expect(cache().freshRecord(for: item) == nil)
    }

    @Test(arguments: [Int.min, Int.max])
    func recordWithAnAbsurdTimestampIsIgnored(createdAt: Int) throws {
        let planted = CacheRecord(
            createdAt: TimeInterval(createdAt),
            window: 60,
            policy: .any,
            session: try #require(Self.session),
            secretHash: Data(repeating: 0, count: 32),
            generation: nil
        )
        try records.add([UInt8](JSONEncoder().encode(planted)), as: AuthCache.recordID(for: item))

        #expect(cache().freshRecord(for: item) == nil)
    }

    @Test func recordWrittenByAnyoneWithoutTheSecretDoesNotCoverIt() throws {
        let forged = CacheRecord(
            createdAt: Self.start.timeIntervalSince1970,
            window: 60,
            policy: .any,
            session: try #require(Self.session),
            secretHash: Data(repeating: 0, count: 32),
            generation: nil
        )
        try records.add([UInt8](JSONEncoder().encode(forged)), as: AuthCache.recordID(for: item))

        let record = try #require(cache().freshRecord(for: item))

        #expect(!AuthCache.covers(record, secret: secret))
    }

    @Test func disabledCacheStoresAndFindsNothing() throws {
        try cache(window: 0).remember(secret, for: original, authenticatedAt: Self.start)
        try cache(session: nil).remember(secret, for: original, authenticatedAt: Self.start)

        #expect(try records.list(service: nil).isEmpty)

        try cache().remember(secret, for: original, authenticatedAt: Self.start)

        #expect(cache(window: 0).freshRecord(for: item) == nil)
    }

    @Test func readFinishingAfterDeletionCannotRecreateTheCache() throws {
        try cache().remember(secret, for: original, authenticatedAt: Self.start)
        try original.remove()
        try cache().forget(item)

        #expect(throws: StoreError.changed) {
            try cache().remember(secret, for: original, authenticatedAt: Self.start)
        }

        #expect(try records.list(service: nil).isEmpty)
    }

    @Test(arguments: [false, true])
    func deletionDuringCacheCreationRemovesOnlyTheStaleWrite(newerApproval: Bool) throws {
        let id = AuthCache.recordID(for: item)
        let observed = ListedItem(
            id: item, generation: original.generation, originalService: nil,
            requirePresent: {
                if try records.state(of: id) == .own {
                    try original.remove()

                    if newerApproval {
                        try records.delete(id)
                        try records.add(bytes("new approval"), as: id)
                    }
                }

                try original.requirePresent()
            },
            remove: original.remove
        )

        #expect(throws: StoreError.changed) {
            try cache().remember(secret, for: observed, authenticatedAt: Self.start)
        }

        if newerApproval {
            #expect(try records.read(id) == bytes("new approval"))
        } else {
            #expect(try records.list(service: nil).isEmpty)
        }
    }

    @Test(arguments: [true, false], [true, false])
    func newestConfirmationWinsAcrossConcurrentReads(sameTab: Bool, olderFinishesLast: Bool) throws {
        let otherTab = SessionScope(sessionID: 200, leaderStartedAt: 2_000, terminal: 8)
        let latestTab = sameTab ? Self.session : otherTab
        let earlier = cache(after: 40)
        let later = cache(session: latestTab, after: 40)
        let reads = [(earlier, Self.start), (later, Self.start + 30)]

        for (reader, confirmation) in olderFinishesLast ? reads.reversed() : reads {
            try reader.remember(secret, for: original, authenticatedAt: confirmation)
        }

        let record = try #require(cache(session: latestTab, after: 70).freshRecord(for: item))

        #expect(record.createdAt == (Self.start + 30).timeIntervalSince1970)
        #expect((earlier.freshRecord(for: item) != nil) == sameTab)
    }

    @Test(arguments: [true, false], [true, false])
    func overlapDuringCacheWriteKeepsTheNewerApproval(existing: Bool, otherIsNewer: Bool) throws {
        let writer = cache(after: 40)
        let otherTime = Self.start + (otherIsNewer ? 30 : 10)

        if existing {
            try writer.remember(secret, for: original, authenticatedAt: Self.start)
        }

        var intervened = false
        let observed = ListedItem(
            id: item, generation: original.generation, originalService: nil,
            requirePresent: {
                if !intervened {
                    intervened = true
                    try writer.remember(secret, for: original, authenticatedAt: otherTime)
                }

                try original.requirePresent()
            },
            remove: original.remove
        )

        try writer.remember(secret, for: observed, authenticatedAt: Self.start + 20)
        let record = try #require(writer.freshRecord(for: item))

        #expect(record.createdAt == (Self.start + (otherIsNewer ? 30 : 20)).timeIntervalSince1970)
    }

    @Test func rememberingAgainReplacesTheRecord() throws {
        try cache().remember(secret, for: original, authenticatedAt: Self.start)
        try cache(after: 40).remember(secret, for: original, authenticatedAt: Self.start + 40)

        let record = try #require(cache(after: 70).freshRecord(for: item))

        #expect(cache(after: 70).age(of: record) == 30)
        #expect(try records.list(service: nil) == [AuthCache.recordID(for: item)])
    }

    @Test func forgetRemovesTheRecordAndToleratesItsAbsence() throws {
        try cache().remember(secret, for: original, authenticatedAt: Self.start)
        try cache().forget(item)
        try cache().forget(item)

        #expect(cache().freshRecord(for: item) == nil)
        #expect(try records.list(service: nil).isEmpty)
    }

    @Test func recordsLiveInTheirOwnNamespace() {
        #expect(AuthCache.recordID(for: item) == ItemID(service: "keychain-touchid-cache:kt-test", account: "sam"))
    }
}

/// A reuse-window record is a Keychain item that any process running as the user can write.
@Suite struct AuthCacheRandomInputTests {
    private static let now = Date(timeIntervalSince1970: 1_000_000)
    private static let session = SessionScope(sessionID: 100, leaderStartedAt: 1_000, terminal: 7)

    private let item = ItemID(service: "kt-test", account: "sam")

    @Test func aForgedRecordIsNeverFreshOutsideTheWindowOrSession() throws {
        var random = RandomInput()

        for _ in 0..<RandomInput.iterations {
            let store = FakeStore()
            let window = random.int(in: 1...Settings.maxCacheSeconds)
            let cache = AuthCache(
                records: store, window: window, policy: .any, session: Self.session, now: { Self.now })

            store.secrets[AuthCache.recordID(for: item)] = forgedRecord(&random, window: window)

            guard let record = cache.freshRecord(for: item) else {
                continue
            }

            try #require(record.session == Self.session, "seed \(random.seed)")
            try #require((0...TimeInterval(window)).contains(cache.age(of: record)), "seed \(random.seed)")
        }
    }

    private func forgedRecord(_ random: inout RandomInput, window: Int) -> [UInt8] {
        let current = Int(Self.now.timeIntervalSince1970)
        let createdAt = random.element(of: [
            Int.min, Int.max, current, current - window, current - window - 1, current + 1,
            random.int(in: Int.min...Int.max),
        ])
        let terminal = random.element(of: [7, 8, UInt32.max])
        let hash = Data(random.bytes(upTo: 40)).base64EncodedString()
        let json = """
            {"createdAt":\(createdAt),"session":{"sessionID":100,"leaderStartedAt":1000,"terminal":\(terminal)},\
            "window":\(window),"policy":"any","secretHash":"\(hash)"}
            """

        return random.element(of: [bytes(json), random.bytes(upTo: 200), Array(bytes(json).dropLast())])
    }
}
