import Foundation

/// The egress proxy URL of a chain, kept in the Keychain, plus a durable "remove it from the egress nodes" intent.
///
/// A Keychain failure is never read as "there is no proxy": only `errSecItemNotFound` means absent. Otherwise an
/// unreadable item would look empty, and saving or deploying would delete the proxy on the servers.
struct ProxySecretStore {
    enum SecretState: Equatable {
        case absent
        case present(String)
        /// The reason is safe to show: it never contains the value.
        case unavailable(String)
    }

    /// What the user asked for in the wizard.
    enum Edit: Equatable {
        case unchanged
        case replace(String)
        case remove
    }

    /// The wizard's choice; an unreadable secret always yields `.unchanged`, whatever the field shows.
    enum Mode: Hashable {
        case unchanged
        case replace
        case remove
    }

    static func edit(for state: SecretState, mode: Mode, input: String) -> Edit {
        if case .unavailable = state { return .unchanged }
        switch mode {
        case .unchanged:
            return .unchanged
        case .replace:
            let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? .unchanged : .replace(value)
        case .remove:
            return state == .absent ? .unchanged : .remove
        }
    }

    let keychain: KeychainStore
    let defaults: UserDefaults

    init(keychain: KeychainStore, defaults: UserDefaults = .standard) {
        self.keychain = keychain
        self.defaults = defaults
    }

    static func account(_ chainID: UUID) -> String { ChainConfig.proxyAccount(chainID) }
    private static func removalKey(_ chainID: UUID) -> String { "chain.proxyRemovalPending.\(chainID.uuidString)" }

    func state(for chainID: UUID) -> SecretState {
        do {
            let data = try keychain.get(account: Self.account(chainID))
            guard let value = String(data: data, encoding: .utf8) else {
                return .unavailable("значение в связке ключей повреждено")
            }
            return .present(value)
        } catch KeychainError.itemNotFound {
            return .absent
        } catch {
            return .unavailable(error.localizedDescription)
        }
    }

    /// Stores a new value. The removal intent is cleared only after the Keychain confirmed the write.
    func set(_ value: String, for chainID: UUID) throws {
        try keychain.set(Data(value.utf8), account: Self.account(chainID))
        finishRemoval(for: chainID)
    }

    /// Deletes the local value and records that it still sits on the egress nodes until a deploy succeeds.
    /// The intent is written first, so a failed delete leaves it in place; the error is propagated.
    func remove(for chainID: UUID) throws {
        if state(for: chainID) != .absent { defaults.set(true, forKey: Self.removalKey(chainID)) }
        try keychain.delete(account: Self.account(chainID))
    }

    func apply(_ edit: Edit, for chainID: UUID) throws {
        switch edit {
        case .unchanged: return
        case .replace(let value): try set(value, for: chainID)
        case .remove: try remove(for: chainID)
        }
    }

    func isRemovalPending(for chainID: UUID) -> Bool {
        defaults.bool(forKey: Self.removalKey(chainID))
    }

    /// Call only after every egress node confirmed the removal (a deploy returned an outcome).
    func finishRemoval(for chainID: UUID) {
        defaults.removeObject(forKey: Self.removalKey(chainID))
    }

    /// What a deploy may send to the egress nodes; nil when the secret cannot be read (the deploy must not start).
    struct DeployPlan: Equatable {
        var proxyURL: String?
        var removeProxy: Bool
    }

    func deployPlan(for chainID: UUID) -> Result<DeployPlan, ProxyUnavailable> {
        switch state(for: chainID) {
        case .present(let value):
            return .success(DeployPlan(proxyURL: value, removeProxy: false))
        case .absent:
            return .success(DeployPlan(proxyURL: nil, removeProxy: isRemovalPending(for: chainID)))
        case .unavailable(let reason):
            return .failure(ProxyUnavailable(reason: reason))
        }
    }
}

struct ProxyUnavailable: LocalizedError, Equatable {
    let reason: String

    var errorDescription: String? {
        "Не удалось прочитать прокси для egress из связки ключей (\(reason)). Развёртывание не запущено, чтобы не удалить и не заменить прокси на серверах. Разблокируйте связку ключей и повторите."
    }
}
