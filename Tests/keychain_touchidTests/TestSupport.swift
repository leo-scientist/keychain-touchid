import Foundation
import Security
@testable import keychain_touchid

extension RootOwned {
    static func temporary(owner: uid_t = getuid()) -> RootOwned {
        RootOwned(root: FileManager.default.temporaryDirectory.deletingLastPathComponent().path, owner: owner)
    }
}

/// A keychain file of its own, so tests never touch the login keychain. It is not added to the search list.
final class TemporaryKeychain {
    let reference: SecKeychain
    let path: String

    /// Where a keychain file of the tests' own would be; nothing is there until one is created.
    static func unusedPath() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("keychain-touchid-test-\(UUID().uuidString).keychain-db").path
    }

    init() throws {
        // Off for the whole test process and never turned back on. A store restores the value it found, so
        // while this stays off no test can show a Keychain dialog, however tests interleave.
        SecKeychainSetUserInteractionAllowed(false)

        path = Self.unusedPath()
        let password = "test"
        var created: SecKeychain?
        let status = SecKeychainCreate(path, UInt32(password.utf8.count), password, false, nil, &created)

        guard status == errSecSuccess, let created else {
            throw StoreError.unexpected(status)
        }

        reference = created
    }

    deinit {
        SecKeychainDelete(reference)
    }

    func lock() {
        SecKeychainLock(reference)
    }

    func store(marker: String = KeychainStore.secretMarker) -> KeychainStore {
        KeychainStore(marker: marker, keychain: reference, allowsUserInteraction: false)
    }

    /// An item as another program would create it: same service and account, no marker.
    func addForeignItem(_ item: ItemID) throws {
        try addItem(item, extra: [:])
    }

    func addSecret(_ item: ItemID, value: String, generation: UUID?) throws {
        if let generation {
            return try store().add(bytes(value), as: item, transfer: generation)
        }

        // Legacy records have the marker but no UUID.
        try addItem(
            item,
            extra: [
                kSecAttrDescription as String: KeychainStore.secretMarker, kSecValueData as String: Data(value.utf8),
            ])
    }

    /// An item with the marker that no program is trusted to read, as one stored by another build looks to this
    /// one: reading it would take the Mac password.
    func addUntrustedItem(_ item: ItemID) throws {
        var access: SecAccess?
        let created = SecAccessCreate("untrusted" as CFString, [] as CFArray, &access)

        guard created == errSecSuccess, let access else {
            throw StoreError.unexpected(created)
        }

        try addItem(
            item,
            extra: [kSecAttrDescription as String: KeychainStore.secretMarker, kSecAttrAccess as String: access]
        )
    }

    private func addItem(_ item: ItemID, extra: [String: Any]) throws {
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: item.service,
            kSecAttrAccount as String: item.account,
            kSecValueData as String: Data("foreign".utf8),
            kSecUseKeychain as String: reference,
        ].merging(extra) { _, new in new }
        let status = SecItemAdd(attributes as CFDictionary, nil)

        guard status == errSecSuccess else {
            throw StoreError.unexpected(status)
        }
    }
}

extension SecretStore {
    func replace(_ item: ItemID, with secret: [UInt8]) throws {
        try replace(capture(item), with: secret)
    }
}

final class FakeStore: SecretStore {
    var secrets: [ItemID: [UInt8]] = [:]
    private var transfers: [ItemID: UUID] = [:]
    private var originalServices: [ItemID: String] = [:]
    var foreignItems: Set<ItemID> = []
    var stateError: StoreError?
    var readError: StoreError?
    var afterReading: () -> Void = {}
    var afterPresenceCheck: () -> Void = {}
    /// Items the Keychain would not let this build read.
    var unreadable: Set<ItemID> = []
    /// Items that cannot be created, whatever the reason.
    var failingAdds: Set<ItemID> = []
    /// Items that cannot be deleted, whatever the reason.
    var failingDeletes: Set<ItemID> = []
    /// Runs just before every attempt to create an item, as a process racing the tool would.
    var beforeAdding: (ItemID) -> Void = { _ in }
    var locked = false
    private(set) var calls: [String] = []

    func state(of item: ItemID) throws -> ItemState {
        if let stateError {
            throw stateError
        }

        if secrets[item] != nil {
            return .own
        }

        return foreignItems.contains(item) ? .foreign : .absent
    }

    func readItem(_ item: ItemID) throws -> StoredSecret {
        calls.append("read")

        defer { afterReading() }

        if let readError {
            throw readError
        }

        guard !unreadable.contains(item) else {
            throw StoreError.accessDenied
        }

        guard let secret = secrets[item] else {
            throw StoreError.notFound
        }

        return try StoredSecret(value: secret, generation: transfers[item], remove: capture(item).remove)
    }

    func add(_ secret: [UInt8], as item: ItemID, transfer: UUID?, originalService: String?) throws {
        calls.append("add")
        beforeAdding(item)

        guard !locked else {
            throw StoreError.locked
        }

        guard !failingAdds.contains(item) else {
            throw StoreError.unexpected(errSecIO)
        }

        guard try state(of: item) == .absent else {
            throw StoreError.duplicateItem
        }

        secrets[item] = secret
        transfers[item] = transfer ?? UUID()
        originalServices[item] = originalService
    }

    func delete(_ item: ItemID, transfer: UUID?) throws {
        calls.append("delete")

        guard transfer == nil || transfers[item] == transfer else {
            throw StoreError.notFound
        }

        guard !failingDeletes.contains(item) else {
            throw StoreError.unexpected(errSecIO)
        }

        guard secrets.removeValue(forKey: item) != nil else {
            throw StoreError.notFound
        }

        unreadable.remove(item)
        transfers[item] = nil
        originalServices[item] = nil
    }

    func isLocked() -> Bool {
        locked
    }

    func capture(_ item: ItemID) throws -> ListedItem {
        guard secrets[item] != nil else {
            throw StoreError.changed
        }

        let generation = transfers[item]

        let requirePresent = { [self] in
            guard secrets[item] != nil, generation == transfers[item] else {
                throw StoreError.changed
            }

            afterPresenceCheck()
        }

        return ListedItem(
            id: item, generation: generation, originalService: originalServices[item], requirePresent: requirePresent
        ) { [self] in
            try requirePresent()
            try delete(item)
        }
    }

    func snapshot(service: String?) throws -> [ListedItem] {
        calls.append("list")

        return try secrets.keys
            .filter { service == nil || $0.service == service }
            .sorted { ($0.service, $0.account) < ($1.service, $1.account) }
            .map(capture)
    }
}

/// Real command flows over fake collaborators, recording what reaches the user.
final class CommandHarness {
    static let item = ItemID(service: "op-token", account: "sam")
    static let session = SessionScope(sessionID: 100, leaderStartedAt: 1_000, terminal: 7)

    let store = FakeStore()
    let records = FakeStore()
    let authenticator = FakeAuthenticator()
    var typedSecret = bytes("typed")
    var clock = Date(timeIntervalSince1970: 1_000_000)
    var writeDelay: TimeInterval = 0
    var writeError: CocoaError?
    var whileWriting: () throws -> Void = {}
    var confirmPurge: () -> Bool = { false }
    private(set) var written: [[UInt8]] = []
    private(set) var notes: [String] = []
    private(set) var secretRequests = 0
    private(set) var handovers = 0
    var record: [UInt8] = []
    var inputError: InputError?
    /// Runs while the secret is being entered, which is after the item's state was looked at.
    var whileEnteringSecret: () throws -> Void = {}

    func commands(
        window: Int = 0, session: SessionScope? = CommandHarness.session, isTerminal: Bool = false,
        keychain: (any SecretStore)? = nil
    ) -> Commands {
        Commands(
            store: keychain ?? store,
            authenticator: authenticator,
            requester: Requester(name: "zsh", origin: .application("Terminal")),
            readSecret: { [self] _ in
                secretRequests += 1
                try whileEnteringSecret()

                if let inputError {
                    throw inputError
                }

                return typedSecret
            },
            cache: AuthCache(
                records: records, window: window, policy: .any, session: session, now: { [self] in clock }),
            handover: { [self] in handovers += 1 },
            readRecord: { [self] in record },
            confirmPurge: confirmPurge,
            output: Output(
                write: { [self] in
                    if let writeError {
                        throw writeError
                    }

                    try whileWriting()
                    clock += writeDelay
                    written.append($0)
                },
                note: { [self] in notes.append($0) },
                isTerminal: isTerminal
            )
        )
    }
}

final class FakeAuthenticator: Authenticator {
    var error: AuthenticationError?
    var onConfirmation: () throws -> Void = {}
    private(set) var reasons: [String] = []

    func authenticate(reason: String) async throws {
        reasons.append(reason)

        if let error {
            throw error
        }

        try onConfirmation()
    }
}

func bytes(_ text: String) -> [UInt8] {
    Array(text.utf8)
}

/// Inputs for the property tests. Every run draws a new seed, which a failure reports; `KEYTAP_TEST_SEED=<seed>`
/// replays it. See docs/development.md#how-the-code-is-tested.
struct RandomInput: RandomNumberGenerator {
    static let iterations = 2_000

    let seed: UInt64
    private var state: UInt64

    init() {
        let replayed = ProcessInfo.processInfo.environment["KEYTAP_TEST_SEED"].flatMap { UInt64($0) }

        seed = replayed ?? UInt64.random(in: .min ... .max)
        state = seed
    }

    /// SplitMix64: the same sequence for the same seed on every machine, unlike the system generator.
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        let mixed = (state ^ (state >> 30)) &* 0xBF58_476D_1CE4_E5B9
        let remixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB

        return remixed ^ (remixed >> 31)
    }

    mutating func int(in range: ClosedRange<Int>) -> Int {
        Int.random(in: range, using: &self)
    }

    mutating func bool() -> Bool {
        Bool.random(using: &self)
    }

    mutating func element<Element>(of elements: [Element]) -> Element {
        elements[int(in: 0...elements.count - 1)]
    }

    mutating func bytes(upTo maxCount: Int) -> [UInt8] {
        (0..<int(in: 0...maxCount)).map { _ in UInt8.random(in: .min ... .max, using: &self) }
    }

    /// Any scalar, but mostly the kinds that can disguise text or trip up a parser.
    mutating func scalar() -> Unicode.Scalar {
        let range: ClosedRange<UInt32> = element(of: [
            0x20...0x7E, 0x00...0x1F, 0x7F...0x9F, 0x0300...0x036F, 0x061C...0x061C, 0x200B...0x200F,
            0x2028...0x202E, 0x2060...0x2069, 0xFEFF...0xFEFF, 0xE0001...0xE007F, 0xA0...0xFFFD,
            0x1_0000...0x10_FFFF,
        ])

        // A surrogate is not a scalar.
        return Unicode.Scalar(UInt32.random(in: range, using: &self)) ?? "?"
    }

    /// Scalars of ordinary text: ASCII, Latin, Cyrillic and CJK letters, combining marks.
    mutating func safeScalar() -> Unicode.Scalar {
        let range: ClosedRange<UInt32> = element(of: [
            0x20...0x7E, 0xC0...0x24F, 0x0300...0x036F, 0x0400...0x04FF, 0x4E00...0x9FFF,
        ])

        return Unicode.Scalar(UInt32.random(in: range, using: &self)) ?? "?"
    }

    mutating func text(upTo maxScalars: Int) -> String {
        String(String.UnicodeScalarView((0..<int(in: 0...maxScalars)).map { _ in scalar() }))
    }

    mutating func safeText(scalars range: ClosedRange<Int>) -> String {
        String(String.UnicodeScalarView((0..<int(in: range)).map { _ in safeScalar() }))
    }
}

/// What can disguise text in the dialog or the terminal, listed independently of `DisplayText.isUnsafe`:
/// controls and escape sequences, bidi marks, embeddings, overrides and isolates, zero-width characters,
/// line and paragraph separators, tag characters.
private let disguisingScalars: [ClosedRange<UInt32>] = [
    0x00...0x1F, 0x7F...0x9F, 0x061C...0x061C, 0x200E...0x200F, 0x202A...0x202E, 0x2066...0x2069,
    0x200B...0x200D, 0x2060...0x2060, 0xFEFF...0xFEFF, 0x2028...0x2029, 0xE0001...0xE0001, 0xE0020...0xE007F,
]

func canDisguise(_ text: String) -> Bool {
    text.unicodeScalars.contains { scalar in disguisingScalars.contains { $0.contains(scalar.value) } }
}
