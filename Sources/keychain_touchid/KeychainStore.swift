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

/// The removal targets the very item that supplied the value, even if its name changes hands.
struct StoredSecret {
    let value: [UInt8]
    let generation: UUID?
    let remove: () throws -> Void
}

/// The old item has already been removed, so a failed write cannot be undone.
struct ReplacementError: Error {
    let cause: any Error
}

/// A metadata-only snapshot for operations that wait for user input.
struct ListedItem {
    let id: ItemID
    let generation: UUID?
    let originalService: String?
    let requirePresent: () throws -> Void
    let remove: () throws -> Void
}

protocol SecretStore {
    func state(of item: ItemID) throws -> ItemState
    func readItem(_ item: ItemID) throws -> StoredSecret
    func add(_ secret: [UInt8], as item: ItemID, transfer: UUID?, originalService: String?) throws
    func delete(_ item: ItemID, transfer: UUID?) throws
    func capture(_ item: ItemID) throws -> ListedItem
    func snapshot(service: String?) throws -> [ListedItem]
    /// A locked keychain refuses every read, exactly as it refuses a program an item does not trust.
    func isLocked() throws -> Bool
}

extension SecretStore {
    func list(service: String?) throws -> [ItemID] {
        try snapshot(service: service).map(\.id)
    }

    func read(_ item: ItemID) throws -> [UInt8] {
        try readItem(item).value
    }

    func add(_ secret: [UInt8], as item: ItemID, transfer: UUID? = nil) throws {
        try add(secret, as: item, transfer: transfer, originalService: nil)
    }

    func delete(_ item: ItemID) throws {
        try delete(item, transfer: nil)
    }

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

    func deleteIfPresent(_ item: ItemID, transfer: UUID? = nil) throws {
        do {
            try delete(item, transfer: transfer)
        } catch StoreError.notFound {
            return
        }
    }

    func replace(_ original: ListedItem, with secret: [UInt8]) throws {
        // A locked keychain lets an item be removed but not created: the old value would be lost for nothing.
        guard try !isLocked() else {
            throw StoreError.locked
        }

        try original.remove()

        do {
            try add(secret, as: original.id)
        } catch {
            throw ReplacementError(cause: error)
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

    func readItem(_ item: ItemID) throws -> StoredSecret {
        let query = query([
            identity(of: item), ownership, searchScope,
            [
                kSecReturnData as String: true,
                kSecReturnRef as String: true,
                kSecReturnAttributes as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ],
        ])
        var result: CFTypeRef?
        let status = withInteractionPolicy { SecItemCopyMatching(query, &result) }

        guard status == errSecSuccess else {
            throw Self.error(for: status)
        }

        guard let row = result as? [String: Any], let data = row[kSecValueData as String] as? Data else {
            throw StoreError.unexpected(errSecInternalError)
        }

        let captured = try listedItem(item, row: row)

        return StoredSecret(value: [UInt8](data), generation: captured.generation, remove: captured.remove)
    }

    private func generation(of row: [String: Any]) -> UUID? {
        (row[kSecAttrGeneric as String] as? Data).flatMap {
            UUID(uuidString: String(decoding: $0, as: UTF8.self))
        }
    }

    private func reference(for row: [String: Any]) throws -> SecKeychainItem {
        guard let reference = row[kSecValueRef as String] as CFTypeRef?,
            CFGetTypeID(reference) == SecKeychainItemGetTypeID()
        else {
            throw StoreError.unexpected(errSecInternalError)
        }

        return reference as! SecKeychainItem
    }

    private func checkReference(_ status: OSStatus) throws {
        if [errSecItemNotFound, errSecInvalidItemRef, errSecInvalidRecord].contains(status) {
            throw StoreError.changed
        }

        try check(status)
    }

    func add(_ secret: [UInt8], as item: ItemID, transfer: UUID?, originalService: String?) throws {
        let attributes = query([
            identity(of: item), ownership, generationAttribute(transfer ?? UUID()),
            originalService.map { [kSecAttrComment as String: $0] } ?? [:],
            [
                kSecUseKeychain as String: keychain,
                kSecValueData as String: Data(secret),
            ],
        ])

        try check(SecItemAdd(attributes, nil))
    }

    func delete(_ item: ItemID, transfer: UUID?) throws {
        let filter = identity(of: item).merging(generationAttribute(transfer)) { _, new in new }

        guard let captured = try matching(filter).first else {
            throw StoreError.notFound
        }

        try captured.remove()
    }

    /// A transfer uses its own ID. Every other write gets a fresh ID, even for identical bytes.
    private func generationAttribute(_ generation: UUID?) -> [String: Any] {
        guard let generation else {
            return [:]
        }

        return [kSecAttrGeneric as String: Data(generation.uuidString.utf8)]
    }

    func isLocked() throws -> Bool {
        var status = SecKeychainStatus()
        try check(SecKeychainGetStatus(keychain, &status))

        return status & kSecUnlockStateStatus == 0
    }

    func capture(_ item: ItemID) throws -> ListedItem {
        guard let original = try matching(identity(of: item)).first else {
            throw StoreError.changed
        }

        return original
    }

    func snapshot(service: String?) throws -> [ListedItem] {
        let filter: [String: Any] =
            service.flatMap { hasSimpleSpelling($0) ? [kSecAttrService as String: $0] : nil } ?? [:]

        return try matching(filter)
            .filter { service == nil || $0.id.service == service }
            .sorted { ($0.id.service, $0.id.account) < ($1.id.service, $1.id.account) }
    }

    private func matching(_ filter: [String: Any]) throws -> [ListedItem] {
        let query = query([
            [kSecClass as String: kSecClassGenericPassword], filter, ownership, searchScope,
            [
                kSecReturnAttributes as String: true,
                kSecReturnRef as String: true,
                kSecMatchLimit as String: kSecMatchLimitAll,
            ],
        ])
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query, &result)

        guard status != errSecItemNotFound else {
            return []
        }

        try check(status)
        guard let rows = result as? [[String: Any]] else {
            throw StoreError.unexpected(errSecInternalError)
        }

        return try rows.compactMap { row -> ListedItem? in
            guard let item = Self.itemID(from: row) else {
                return nil
            }

            return try listedItem(item, row: row)
        }
    }

    private var ownership: [String: Any] {
        [kSecAttrDescription as String: marker]
    }

    private var searchScope: [String: Any] {
        [kSecMatchSearchList as String: [keychain]]
    }

    private func listedItem(_ item: ItemID, row: [String: Any]) throws -> ListedItem {
        let reference = try reference(for: row)
        let generic = row[kSecAttrGeneric as String] as? Data
        let requirePresent = { [self] in
            // Passing no output pointers checks the original record without reading its value.
            try checkReference(SecKeychainItemCopyAttributesAndData(reference, nil, nil, nil, nil, nil))
            try checkAttributes(of: reference, item: item, generic: generic)
        }

        return ListedItem(
            id: item, generation: generation(of: row), originalService: row[kSecAttrComment as String] as? String,
            requirePresent: requirePresent,
            remove: {
                try requirePresent()
                try checkReference(SecKeychainItemDelete(reference))
            }
        )
    }

    /// Editing the marker or names in place can leave the original reference valid.
    private func checkAttributes(of reference: SecKeychainItem, item: ItemID, generic: Data?) throws {
        let query = query([
            searchScope,
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecMatchItemList as String: [reference],
                kSecReturnAttributes as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ],
        ])
        var result: CFTypeRef?
        try checkReference(SecItemCopyMatching(query, &result))

        guard let attributes = result as? [String: Any], let current = Self.itemID(from: attributes),
            current.service.utf8.elementsEqual(item.service.utf8),
            current.account.utf8.elementsEqual(item.account.utf8),
            attributes[kSecAttrDescription as String] as? String == marker,
            attributes[kSecAttrGeneric as String] as? Data == generic
        else {
            throw StoreError.changed
        }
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
