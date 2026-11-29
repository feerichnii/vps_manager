import Foundation
import Security

enum KeychainError: LocalizedError {
    case unexpectedStatus(OSStatus)
    case itemNotFound

    var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "код \(status)"
            return "Ошибка Keychain: \(message)"
        case .itemNotFound:
            return "Секрет не найден в Keychain."
        }
    }
}

/// Where secrets are stored.
protocol KeychainBackend: Sendable {
    func set(_ data: Data, account: String) throws
    /// Throws `KeychainError.itemNotFound` when there is no such item.
    func get(account: String) throws -> Data
    func delete(account: String) throws
    func accounts() throws -> [String]
}

/// Preferences for the Keychain (UserDefaults).
enum KeychainSettings {
    static let requireUserPresenceKey = "keychain.requireUserPresence"

    /// Ask for Touch ID / the login password every time a stored key is read. Off by default: every SSH connection
    /// reads the key, so this would prompt constantly. Only effective with the data protection keychain.
    static var requireUserPresence: Bool {
        get { UserDefaults.standard.bool(forKey: requireUserPresenceKey) }
        set { UserDefaults.standard.set(newValue, forKey: requireUserPresenceKey) }
    }
}

/// Generic-password items through `SecItem`.
///
/// * `dataProtection == false`: the file-based login keychain (works with any signature, including ad-hoc).
/// * `dataProtection == true`: the data protection keychain: items are bound to the app's signing identity and
///   `WhenUnlockedThisDeviceOnly`. It needs an application identifier, i.e. a build signed with a Team ID.
struct SecItemBackend: KeychainBackend {
    let service: String
    var dataProtection = false
    var requireUserPresence: @Sendable () -> Bool = { false }

    private func base(_ account: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        if let account { query[kSecAttrAccount as String] = account }
        if dataProtection { query[kSecUseDataProtectionKeychain as String] = true }
        return query
    }

    func set(_ data: Data, account: String) throws {
        let query = base(account)
        var attributes: [String: Any] = [kSecValueData as String: data]
        if dataProtection {
            if requireUserPresence(),
               let control = SecAccessControlCreateWithFlags(
                   nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .userPresence, nil
               ) {
                attributes[kSecAttrAccessControl as String] = control
            } else {
                attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            }
        } else {
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        }

        // Access control cannot be changed by an update, so replace the item when it exists.
        if attributes[kSecAttrAccessControl as String] != nil { SecItemDelete(query as CFDictionary) }
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        switch status {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            var add = query
            add.merge(attributes) { $1 }
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw KeychainError.unexpectedStatus(addStatus) }
        default:
            throw KeychainError.unexpectedStatus(status)
        }
    }

    func get(account: String) throws -> Data {
        var query = base(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { throw KeychainError.itemNotFound }
            return data
        case errSecItemNotFound:
            throw KeychainError.itemNotFound
        default:
            throw KeychainError.unexpectedStatus(status)
        }
    }

    func delete(account: String) throws {
        let status = SecItemDelete(base(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    func accounts() throws -> [String] {
        var query = base()
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            return (result as? [[String: Any]])?.compactMap { $0[kSecAttrAccount as String] as? String } ?? []
        case errSecItemNotFound:
            return []
        default:
            throw KeychainError.unexpectedStatus(status)
        }
    }
}

/// Secrets storage with an optional one-way migration from the legacy login keychain to the data protection one.
struct KeychainStore: Sendable {
    let service: String
    private let primary: KeychainBackend
    /// Source of items to migrate; non-nil only when `primary` is the data protection keychain.
    private let legacy: KeychainBackend?

    init(service: String, primary: KeychainBackend, legacy: KeychainBackend? = nil) {
        self.service = service
        self.primary = primary
        self.legacy = legacy
    }

    /// Legacy login keychain only.
    init(service: String) {
        self.init(service: service, primary: SecItemBackend(service: service))
    }

    /// Keychain service name. It is the bundle identifier, but the literal is the source of truth: existing items
    /// live under it, so a differently named build (e.g. a fork with its own id) must not silently lose access.
    static let defaultService = "com.feerichnii.VPSManager"

    static var serviceFromBundle: String {
        let id = Bundle.main.bundleIdentifier ?? ""
        return id == defaultService ? id : defaultService
    }

    enum Backing: Equatable, Sendable {
        case legacy
        case dataProtection
    }

    /// The data protection keychain only works with an application identifier (a Team ID signature) and a matching
    /// entitlement; otherwise the legacy keychain stays in use so that nothing breaks for ad-hoc builds.
    static func backing(hasTeamID: Bool, dataProtectionUsable: Bool) -> Backing {
        hasTeamID && dataProtectionUsable ? .dataProtection : .legacy
    }

    /// Whether the running build is signed with a Team ID.
    static var hasTeamID: Bool {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return false }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return false }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return false }
        return (dict[kSecCodeInfoTeamIdentifier as String] as? String)?.isEmpty == false
    }

    /// Tries a throw-away item in the data protection keychain (fails with -34018 without the entitlement).
    static func probeDataProtection(service: String) -> Bool {
        let probe = SecItemBackend(service: service + ".probe", dataProtection: true)
        let account = "probe-\(UUID().uuidString)"
        defer { try? probe.delete(account: account) }
        return (try? probe.set(Data("probe".utf8), account: account)) != nil
    }

    static let currentBacking: Backing = {
        let team = hasTeamID
        return backing(hasTeamID: team, dataProtectionUsable: team && probeDataProtection(service: defaultService))
    }()

    static func make(service: String, backing: Backing) -> KeychainStore {
        switch backing {
        case .legacy:
            return KeychainStore(service: service)
        case .dataProtection:
            return KeychainStore(
                service: service,
                primary: SecItemBackend(
                    service: service,
                    dataProtection: true,
                    requireUserPresence: { KeychainSettings.requireUserPresence }
                ),
                legacy: SecItemBackend(service: service)
            )
        }
    }

    static let shared = make(service: serviceFromBundle, backing: currentBacking)

    // MARK: Operations

    func set(_ data: Data, account: String) throws {
        try primary.set(data, account: account)
        // A stale legacy copy would be migrated over the new value later.
        try? legacy?.delete(account: account)
    }

    func get(account: String) throws -> Data {
        do {
            return try primary.get(account: account)
        } catch KeychainError.itemNotFound {
            guard let legacy else { throw KeychainError.itemNotFound }
            let data = try legacy.get(account: account)
            migrate(data, account: account)
            return data
        }
    }

    func delete(account: String) throws {
        try primary.delete(account: account)
        try? legacy?.delete(account: account)
    }

    /// Moves every legacy item into the data protection keychain. Returns how many were migrated.
    /// An item stays in the legacy keychain if copying it fails, so nothing is ever lost.
    @discardableResult
    func migrateLegacyItems() -> Int {
        guard let legacy, let accounts = try? legacy.accounts() else { return 0 }
        var moved = 0
        for account in accounts {
            guard let data = try? legacy.get(account: account) else { continue }
            if migrate(data, account: account) { moved += 1 }
        }
        return moved
    }

    /// Re-saves all items so that a changed protection setting (user presence) applies to them.
    @discardableResult
    func reprotectAll() -> Int {
        guard let accounts = try? primary.accounts() else { return 0 }
        var count = 0
        for account in accounts {
            guard let data = try? primary.get(account: account), (try? primary.set(data, account: account)) != nil else { continue }
            count += 1
        }
        return count
    }

    @discardableResult
    private func migrate(_ data: Data, account: String) -> Bool {
        guard (try? primary.set(data, account: account)) != nil,
              let copy = try? primary.get(account: account), copy == data else { return false }
        try? legacy?.delete(account: account)
        return true
    }
}
