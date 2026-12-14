import Foundation
import Security

enum ItemState: Equatable {
    case absent
    case own
    /// Same service and account, but not created by this tool.
    case foreign
}

enum StoreError: Error, Equatable {
    case notFound
    case duplicateItem
    case changed
    case ambiguousName
    case accessDenied
    case locked
    case unexpected(OSStatus)
}

protocol SecretStore {
    func state(of item: ItemID) throws -> ItemState
    func read(_ item: ItemID) throws -> [UInt8]
    func add(_ secret: [UInt8], as item: ItemID) throws
    func delete(_ item: ItemID) throws
    func list(service: String?) throws -> [ItemID]
    /// A locked keychain refuses every read, exactly as it refuses a program an item does not trust.
    func isLocked() throws -> Bool
}

extension SecretStore {
    private static var replaceAttempts: Int { 3 }

    /// Old builds stored the caller's exact bytes. Swift equality matches canonically equivalent spellings,
    /// while the file-based Keychain needs the original bytes. Never choose between two matches.
    func resolved(_ item: ItemID) throws -> ItemID {
        guard !hasSimpleSpelling(item.service) || !hasSimpleSpelling(item.account) else {
            return item
        }

        let matches = try list(service: item.service).filter { $0 == item }

        guard matches.count <= 1 else {
            throw StoreError.ambiguousName
        }

        guard let stored = matches.first else {
            return item
        }

        return try Arguments.item(service: stored.service, account: stored.account)
    }

    func deleteIfPresent(_ item: ItemID) throws {
        do {
            try delete(item)
        } catch StoreError.notFound {
            return
        }
    }

    /// Only remove marked items, even if the name changed hands while waiting for input.
    func replace(_ item: ItemID, with secret: [UInt8]) throws {
        // A locked keychain lets an item be removed but not created: the old value would be lost for nothing.
        guard try !isLocked() else {
            throw StoreError.locked
        }

        do {
            try delete(item)
        } catch StoreError.notFound {
            throw StoreError.changed
        }

        for attempt in 1...Self.replaceAttempts {
            do {
                return try add(secret, as: item)
            } catch StoreError.duplicateItem where attempt < Self.replaceAttempts {
                try deleteIfPresent(item)
            }
        }
    }
}

/// Common names that cannot have a different canonical spelling, so an exact query suffices.
private func hasSimpleSpelling(_ name: String) -> Bool {
    name.wholeMatch(of: /[a-z0-9._-]+/) != nil
}

/// Generic-password items in the file-based keychain, limited to those carrying `marker`.
/// See docs/keychain.md.
struct KeychainStore: SecretStore {
    static let secretMarker = "keychain-touchid secret"

    private static let loginKeychainPath = "/Library/Keychains/login.keychain-db"

    let marker: String
    /// The one keychain every operation is confined to: the login keychain, or a throwaway one in tests.
    let keychain: SecKeychain
    /// When false, a read the Keychain would ask the user about fails with `accessDenied` instead.
    let allowsUserInteraction: Bool

    init(marker: String = secretMarker, keychain: SecKeychain, allowsUserInteraction: Bool = true) {
        self.marker = marker
        self.keychain = keychain
        self.allowsUserInteraction = allowsUserInteraction
    }

    /// The user's login keychain, at its fixed place in the home directory the user database names.
    ///
    /// Not the default keychain, not the search list and not the environment: a process running as the user
    /// can change each of them, and a secret created in a keychain that process made would be its to read.
    /// See docs/keychain.md#which-keychain.
    static func loginKeychain() throws -> SecKeychain {
        guard let home = getpwuid(getuid())?.pointee.pw_dir else {
            throw StoreError.unexpected(errSecNoSuchKeychain)
        }

        return try keychain(at: String(cString: home) + loginKeychainPath)
    }

    /// Opening succeeds whether or not the file exists, and a search in a keychain that does not exist finds
    /// nothing. So the keychain is asked for its status: a missing one is an error, not an empty one.
    static func keychain(at path: String) throws -> SecKeychain {
        var keychain: SecKeychain?
        let opened = SecKeychainOpen(path, &keychain)

        guard opened == errSecSuccess, let keychain else {
            throw error(for: opened)
        }

        var status = SecKeychainStatus()
        let found = SecKeychainGetStatus(keychain, &status)

        guard found == errSecSuccess else {
            throw error(for: found)
        }

        return keychain
    }

    func state(of item: ItemID) throws -> ItemState {
        if try exists(identity(of: item), ownership) {
            return .own
        }

        return try exists(identity(of: item)) ? .foreign : .absent
    }

    func read(_ item: ItemID) throws -> [UInt8] {
        let query = query([
            identity(of: item), ownership, searchScope,
            [
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ],
        ])
        var result: CFTypeRef?
        let status = withInteractionPolicy { SecItemCopyMatching(query, &result) }

        guard status == errSecSuccess else {
            throw Self.error(for: status)
        }

        guard let data = result as? Data else {
            throw StoreError.unexpected(errSecInternalError)
        }

        return [UInt8](data)
    }

    func add(_ secret: [UInt8], as item: ItemID) throws {
        let attributes = query([
            identity(of: item), ownership,
            [
                kSecUseKeychain as String: keychain,
                kSecValueData as String: Data(secret),
            ],
        ])

        try check(SecItemAdd(attributes, nil))
    }

    func delete(_ item: ItemID) throws {
        guard try remove([identity(of: item), ownership]) else {
            throw StoreError.notFound
        }
    }

    func isLocked() throws -> Bool {
        var status = SecKeychainStatus()
        try check(SecKeychainGetStatus(keychain, &status))

        return status & kSecUnlockStateStatus == 0
    }

    func list(service: String?) throws -> [ItemID] {
        let filter: [String: Any] =
            service.flatMap { hasSimpleSpelling($0) ? [kSecAttrService as String: $0] : nil } ?? [:]
        let query = query([
            [kSecClass as String: kSecClassGenericPassword], filter, ownership, searchScope,
            [
                kSecReturnAttributes as String: true,
                kSecMatchLimit as String: kSecMatchLimitAll,
            ],
        ])
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query, &result)

        guard status != errSecItemNotFound else {
            return []
        }

        try check(status)
        let rows = result as? [[String: Any]] ?? []

        return rows.compactMap(Self.itemID)
            .filter { service == nil || $0.service == service }
            .sorted { ($0.service, $0.account) < ($1.service, $1.account) }
    }

    private var ownership: [String: Any] {
        [kSecAttrDescription as String: marker]
    }

    private var searchScope: [String: Any] {
        [kSecMatchSearchList as String: [keychain]]
    }

    /// Removes every matching item and tells whether there was any.
    ///
    /// Goes through item references rather than `SecItemDelete`, which refuses an item another program
    /// created (`errSecInvalidOwnerEdit`), including one stored by an earlier build of this tool.
    /// See docs/keychain.md#what-another-program-can-do.
    private func remove(_ criteria: [[String: Any]]) throws -> Bool {
        let query = query(
            criteria + [
                searchScope,
                [
                    kSecReturnRef as String: true,
                    kSecMatchLimit as String: kSecMatchLimitAll,
                ],
            ])
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query, &result)

        guard status != errSecItemNotFound else {
            return false
        }

        try check(status)
        let references = result as? [SecKeychainItem] ?? []

        for reference in references {
            try check(SecKeychainItemDelete(reference))
        }

        return !references.isEmpty
    }

    private func identity(of item: ItemID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: item.service,
            kSecAttrAccount as String: item.account,
        ]
    }

    private func query(_ parts: [[String: Any]]) -> CFDictionary {
        parts.reduce(into: [String: Any]()) { whole, part in whole.merge(part) { _, new in new } } as CFDictionary
    }

    /// Looks at attributes only, which the Keychain allows to any program.
    private func exists(_ criteria: [String: Any]...) throws -> Bool {
        let query = query(
            criteria + [
                searchScope,
                [
                    kSecReturnAttributes as String: true,
                    kSecMatchLimit as String: kSecMatchLimitOne,
                ],
            ])
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query, &result)

        guard status != errSecItemNotFound else {
            return false
        }

        try check(status)

        return true
    }

    /// The switch is process-wide and deprecated without a replacement.
    /// See docs/keychain.md#reading-without-asking-the-user.
    private func withInteractionPolicy<Result>(_ body: () -> Result) -> Result {
        guard !allowsUserInteraction else {
            return body()
        }

        var wasAllowed: DarwinBoolean = true
        SecKeychainGetUserInteractionAllowed(&wasAllowed)
        SecKeychainSetUserInteractionAllowed(false)

        defer {
            SecKeychainSetUserInteractionAllowed(wasAllowed.boolValue)
        }

        return body()
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw Self.error(for: status)
        }
    }

    static func error(for status: OSStatus) -> StoreError {
        switch status {
        case errSecItemNotFound:
            .notFound
        case errSecDuplicateItem:
            .duplicateItem
        case errSecAuthFailed, errSecUserCanceled, errSecInteractionNotAllowed:
            .accessDenied
        default:
            .unexpected(status)
        }
    }

    private static func itemID(from row: [String: Any]) -> ItemID? {
        guard let service = row[kSecAttrService as String] as? String,
            let account = row[kSecAttrAccount as String] as? String
        else {
            return nil
        }

        return ItemID(service: service, account: account)
    }
}
