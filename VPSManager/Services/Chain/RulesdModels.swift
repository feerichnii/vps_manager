import Foundation

// Responses of `rulesd … --json` (contract api: 1). The Go side keeps golden files for every response in
// server/internal/cli/testdata; RulesdContractTests decodes each of them with these types.
// Keys are snake_case on the wire and decoded with `.convertFromSnakeCase`.

struct RulesdVersion: Decodable, Sendable, Equatable {
    let api: Int
    let rulesd: String
    let mihomo: String
    let installed: Bool
    let role: String
    /// Additive capabilities within api 1. nil on an older server.
    let features: [String]?
    /// Digests of the installed binaries. nil on an older server: identity is then unknown, not current.
    let rulesdSha256: String?
    let mihomoSha256: String?

    enum CodingKeys: String, CodingKey {
        case api, rulesd, mihomo, installed, role, features
        case rulesdSha256 = "rulesd_sha256"
        case mihomoSha256 = "mihomo_sha256"
    }

    func supports(_ feature: String) -> Bool { features?.contains(feature) == true }
}

/// Whether the node already runs exactly these binaries. Version strings are not enough: the same tag can be rebuilt.
enum InstallIdentity {
    static func isCurrent(_ installed: RulesdVersion, role: String, rulesdSHA256: String, mihomoSHA256: String) -> Bool {
        installed.installed
            && installed.api == RulesdClient.supportedAPI
            && installed.role == role
            && installed.rulesdSha256 == rulesdSHA256
            && installed.mihomoSha256 == mihomoSHA256
    }
}

enum RuleMatch: String, Codable, CaseIterable, Sendable {
    case domainSuffix = "domain_suffix"
    case domain
    case ipCIDR = "ip_cidr"

    var title: String {
        switch self {
        case .domainSuffix: "Домен и поддомены"
        case .domain: "Точный домен"
        case .ipCIDR: "Сеть (CIDR)"
        }
    }
}

struct RoutingRule: Codable, Sendable, Hashable, Identifiable {
    var match: RuleMatch
    var value: String
    var outbound: String

    /// Identity for SwiftUI lists; the server identifies rules by match + value (duplicates are rejected there).
    var id: String { "\(match.rawValue)|\(value)" }
}

struct RulesSet: Decodable, Sendable, Equatable {
    let revision: String
    let role: String
    let `default`: String
    let rules: [RoutingRule]
}

/// What `rules replace --file` reads: the whole set, in order.
struct RulesReplacement: Encodable, Sendable {
    let `default`: String
    let rules: [RoutingRule]
}

struct RevisionChange: Decodable, Sendable, Equatable {
    let revision: String
    let changed: Bool
}

struct NodeOutbound: Codable, Sendable, Hashable {
    var name: String
    var type: String
    var address: String?
    var fromEnv: String?
    var members: [String]?
    var checkURL: String?
    var interval: Int?

    var isGroup: Bool { ["fallback", "url-test", "load-balance"].contains(type) }

    enum CodingKeys: String, CodingKey {
        case name, type, address, members, interval
        case fromEnv = "from_env"
        case checkURL = "check_url"
    }
}

struct NodeDescription: Decodable, Sendable, Equatable {
    let revision: String
    let role: String
    let socksPort: Int
    let controllerPort: Int
    let outbounds: [NodeOutbound]

    enum CodingKeys: String, CodingKey {
        case revision, role, outbounds
        case socksPort = "socks_port"
        case controllerPort = "controller_port"
    }

    /// Names a rule may point to: `direct` always exists, plus every outbound and group declared on the node.
    var targets: [String] { ["direct"] + outbounds.map(\.name) }
}

struct RouteResult: Decodable, Sendable, Equatable {
    struct Match: Decodable, Sendable, Equatable {
        let index: Int
        let rule: RoutingRule
    }

    let target: String
    let kind: String
    let match: Match?
    let outbound: String
    let resolved: String?
    let resolvedError: String?

    enum CodingKeys: String, CodingKey {
        case target, kind, match, outbound, resolved
        case resolvedError = "resolved_error"
    }
}

struct RulesDiff: Decodable, Sendable, Equatable {
    struct DefaultChange: Decodable, Sendable, Equatable {
        let from: String
        let to: String
    }

    let pending: Bool
    let rulesRevision: String
    let appliedRulesRevision: String
    let nodeChanged: Bool
    let changesKnown: Bool
    let `default`: DefaultChange?
    let added: [RoutingRule]
    let removed: [RoutingRule]
    let reordered: Bool
    /// Secrets in env changed since the last apply. nil — unknown (older rulesd or a node not applied since
    /// secret generations appeared); the server then reports `pending` itself.
    var secretChanged: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case pending, added, removed, reordered
        case rulesRevision = "rules_revision"
        case appliedRulesRevision = "applied_rules_revision"
        case nodeChanged = "node_changed"
        case secretChanged = "secret_changed"
        case changesKnown = "changes_known"
        case `default`
    }
}

/// `runtime_state` (additive in api 1). A server that does not send it, or sends a value this build does not know,
/// is `.unknown`: the absence of a claim is never read as "healthy".
enum RulesdRuntimeState: String, Decodable, Sendable, Equatable {
    case healthy
    case starting
    case degraded
    case down
    case unknown

    init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

/// Fields every operation response may carry (`operation_id`, `runtime_state`, `recovery_required`).
/// Older servers omit them, so each one is optional on the wire.
enum RulesdOperationKeys: String, CodingKey {
    case operationID = "operation_id"
    case runtimeState = "runtime_state"
    case recoveryRequired = "recovery_required"
    case configChanged = "config_changed"
    case runtimeRepaired = "runtime_repaired"
}

struct ApplyResult: Decodable, Sendable, Equatable {
    let revision: String
    let nodeRevision: String
    let changed: Bool
    let historyID: String?
    let warnings: [String]
    /// Only in `rollback` responses.
    let restoredID: String?
    var operationID: String? = nil
    var runtimeState: RulesdRuntimeState = .unknown
    /// nil — the server did not say (older rulesd).
    var recoveryRequired: Bool? = nil
    /// mihomo.yaml was replaced. nil — older rulesd.
    var configChanged: Bool? = nil
    /// mihomo was not running and was restarted with the same config. nil — older rulesd.
    var runtimeRepaired: Bool? = nil

    /// One line for the deploy log: whether anything was restarted is what the user cares about.
    var outcome: String {
        if runtimeRepaired == true { return "mihomo не работал — перезапущен с тем же конфигом" }
        if configChanged == false { return "без изменений, mihomo не перезапускался" }
        return changed ? "применено" : "без изменений"
    }

    enum CodingKeys: String, CodingKey {
        case revision, changed, warnings
        case nodeRevision = "node_revision"
        case historyID = "history_id"
        case restoredID = "restored_id"
    }
}

extension ApplyResult {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        revision = try c.decode(String.self, forKey: .revision)
        nodeRevision = try c.decode(String.self, forKey: .nodeRevision)
        changed = try c.decode(Bool.self, forKey: .changed)
        historyID = try c.decodeIfPresent(String.self, forKey: .historyID)
        warnings = try c.decode([String].self, forKey: .warnings)
        restoredID = try c.decodeIfPresent(String.self, forKey: .restoredID)
        let op = try decoder.container(keyedBy: RulesdOperationKeys.self)
        operationID = try op.decodeIfPresent(String.self, forKey: .operationID)
        runtimeState = try op.decodeIfPresent(RulesdRuntimeState.self, forKey: .runtimeState) ?? .unknown
        recoveryRequired = try op.decodeIfPresent(Bool.self, forKey: .recoveryRequired)
        configChanged = try op.decodeIfPresent(Bool.self, forKey: .configChanged)
        runtimeRepaired = try op.decodeIfPresent(Bool.self, forKey: .runtimeRepaired)
    }
}

struct HistoryEntry: Decodable, Sendable, Equatable, Identifiable {
    let id: String
    let revision: String
    /// RFC 3339 timestamp as sent by the server; parsed for display only.
    let at: String
    let `default`: String
    let rules: Int
    let applied: Bool

    var date: Date? { ISO8601DateFormatter().date(from: at) }
}

struct HistoryList: Decodable, Sendable, Equatable {
    let entries: [HistoryEntry]
}

struct InstallStep: Decodable, Sendable, Equatable {
    let name: String
    let changed: Bool
    let detail: String?
}

struct InstallResult: Decodable, Sendable, Equatable {
    let role: String
    let release: String
    let changed: Bool
    let steps: [InstallStep]
}

struct UninstallResult: Decodable, Sendable, Equatable {
    let purged: Bool
    let changed: Bool
    let steps: [InstallStep]
}

struct LinkKey: Decodable, Sendable, Equatable {
    let publicKey: String
    let fingerprint: String
    let created: Bool

    enum CodingKeys: String, CodingKey {
        case fingerprint, created
        case publicKey = "public_key"
    }
}

struct LinkAuthorization: Decodable, Sendable, Equatable {
    let name: String
    let user: String
    let socksPort: Int
    let fingerprint: String
    /// The egress host key as the egress itself reports it; the ingress pins it in its known_hosts.
    let hostKey: String?
    let hostKeyFingerprint: String?
    let changed: Bool
    let authorizedLine: String

    enum CodingKeys: String, CodingKey {
        case name, user, fingerprint, changed
        case socksPort = "socks_port"
        case hostKey = "host_key"
        case hostKeyFingerprint = "host_key_fingerprint"
        case authorizedLine = "authorized_line"
    }
}

struct LinkAdded: Decodable, Sendable, Equatable {
    let name: String
    let unit: String
    let address: String
    let localPort: Int
    let group: String?
    let members: [String]?
    let changed: Bool
    let listening: Bool
    let hostKeyFingerprint: String
    let nodeRevision: String

    enum CodingKeys: String, CodingKey {
        case name, unit, address, group, members, changed, listening
        case localPort = "local_port"
        case hostKeyFingerprint = "host_key_fingerprint"
        case nodeRevision = "node_revision"
    }
}

/// Answer of `link order`: members of the fallback group, the primary one first.
struct LinkOrdered: Decodable, Sendable, Equatable {
    let group: String
    let members: [String]
    let changed: Bool
    let nodeRevision: String

    enum CodingKeys: String, CodingKey {
        case group, members, changed
        case nodeRevision = "node_revision"
    }
}

struct LinkRemoved: Decodable, Sendable, Equatable {
    let name: String
    let changed: Bool
    let removedGroups: [String]?

    enum CodingKeys: String, CodingKey {
        case name, changed
        case removedGroups = "removed_groups"
    }
}

struct SecretSetResult: Decodable, Sendable, Equatable {
    let name: String
    let changed: Bool
    let pending: Bool
}

struct SecretStatus: Decodable, Sendable, Equatable {
    let set: [String: Bool]
}

struct NodeStatus: Decodable, Sendable, Equatable {
    struct Mihomo: Decodable, Sendable, Equatable {
        let active: Bool
        let controller: Bool
        let controllerError: String?

        enum CodingKeys: String, CodingKey {
            case active, controller
            case controllerError = "controller_error"
        }
    }

    struct Link: Decodable, Sendable, Equatable, Identifiable {
        let name: String
        let host: String
        let port: Int
        let user: String
        let localPort: Int
        let remotePort: Int
        let unit: String
        let listening: Bool
        let inNode: Bool
        let alive: Bool?
        let delayMS: Int

        var id: String { name }

        enum CodingKeys: String, CodingKey {
            case name, host, port, user, unit, listening, alive
            case localPort = "local_port"
            case remotePort = "remote_port"
            case inNode = "in_node"
            case delayMS = "delay_ms"
        }
    }

    struct Member: Decodable, Sendable, Equatable {
        let name: String
        let alive: Bool?
        let delayMS: Int

        enum CodingKeys: String, CodingKey {
            case name, alive
            case delayMS = "delay_ms"
        }
    }

    struct Group: Decodable, Sendable, Equatable, Identifiable {
        let name: String
        let type: String
        let now: String?
        let members: [Member]

        var id: String { name }
    }

    let role: String
    let mihomo: Mihomo
    let links: [Link]
    let groups: [Group]
    let authorized: [String]
    var operationID: String? = nil
    var runtimeState: RulesdRuntimeState = .unknown
    /// nil — the server did not say (older rulesd).
    var recoveryRequired: Bool? = nil
    /// Secrets in env changed since the last apply; nil — unknown.
    var secretChanged: Bool? = nil
    /// An operation on the node was cut off before commit: `runtimeState` is what runs now, the next mutation
    /// starts with recovery. nil — none, or an older server.
    var recoveryPending: Bool? = nil
    /// The server could not read its operation journal; mutations there are refused.
    var recoveryJournalError: String? = nil
    /// An install/upgrade was cut off; the next mutation first returns the node to its pre-install state.
    var installPending: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case role, mihomo, links, groups, authorized
        case secretChanged = "secret_changed"
        case recoveryPending = "recovery_pending"
        case recoveryJournalError = "recovery_journal_error"
        case installPending = "install_pending"
    }
}

/// Answer of `link revoke`: the key is gone for new logins; what happened to open sessions is said separately.
struct LinkRevoked: Decodable, Sendable, Equatable {
    let name: String
    let changed: Bool
    let keyRemoved: Bool
    let sessionsDropped: Bool
    /// "none" | "unknown"; nil — the key was not there (older server: always nil).
    let sessionsRemaining: String?
    /// "other_links_authorized" | "pkill_failed".
    let sessionsDropReason: String?

    enum CodingKeys: String, CodingKey {
        case name, changed
        case keyRemoved = "key_removed"
        case sessionsDropped = "sessions_dropped"
        case sessionsRemaining = "sessions_remaining"
        case sessionsDropReason = "sessions_drop_reason"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        changed = try c.decode(Bool.self, forKey: .changed)
        keyRemoved = try c.decodeIfPresent(Bool.self, forKey: .keyRemoved) ?? changed
        sessionsDropped = try c.decodeIfPresent(Bool.self, forKey: .sessionsDropped) ?? false
        sessionsRemaining = try c.decodeIfPresent(String.self, forKey: .sessionsRemaining)
        sessionsDropReason = try c.decodeIfPresent(String.self, forKey: .sessionsDropReason)
    }

    /// One line for the deploy journal.
    var summary: String {
        guard keyRemoved else { return "ключа уже не было" }
        switch sessionsRemaining {
        case "none": return "ключ удалён, открытые сеансы оборваны"
        case "unknown" where sessionsDropReason == "other_links_authorized": return "ключ удалён; открытые сеансы могли остаться (на узле есть другие связи)"
        default: return sessionsDropped ? "ключ удалён, сеансы оборваны" : "ключ удалён; состояние открытых сеансов неизвестно"
        }
    }
}

extension NodeStatus {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        role = try c.decode(String.self, forKey: .role)
        mihomo = try c.decode(Mihomo.self, forKey: .mihomo)
        links = try c.decode([Link].self, forKey: .links)
        groups = try c.decode([Group].self, forKey: .groups)
        authorized = try c.decode([String].self, forKey: .authorized)
        secretChanged = try c.decodeIfPresent(Bool.self, forKey: .secretChanged)
        recoveryPending = try c.decodeIfPresent(Bool.self, forKey: .recoveryPending)
        installPending = try c.decodeIfPresent(Bool.self, forKey: .installPending)
        recoveryJournalError = try c.decodeIfPresent(String.self, forKey: .recoveryJournalError)
        let op = try decoder.container(keyedBy: RulesdOperationKeys.self)
        operationID = try op.decodeIfPresent(String.self, forKey: .operationID)
        runtimeState = try op.decodeIfPresent(RulesdRuntimeState.self, forKey: .runtimeState) ?? .unknown
        recoveryRequired = try op.decodeIfPresent(Bool.self, forKey: .recoveryRequired)
    }
}

struct DoctorReport: Decodable, Sendable, Equatable {
    struct Check: Decodable, Sendable, Equatable {
        let name: String
        let status: String
        let detail: String?
    }

    let ok: Bool
    let checks: [Check]
}

/// `rulesd operation ID`: the journal of one apply/rollback. `result` is present only when committed.
struct OperationStatusResponse: Decodable, Sendable {
    let operation: OperationStatus
    /// The node lock is held: an unfinished operation is probably still running.
    let running: Bool
}

struct OperationStatus: Decodable, Sendable {
    struct Failure: Decodable, Sendable, Equatable {
        let code: String
        let message: String
    }

    let id: String
    let kind: String
    let phase: String
    let finished: Bool
    let problem: String?
    let error: Failure?
    let result: ApplyResult?
    let startedAt: String
    let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case id, kind, phase, finished, problem, error, result
        case startedAt = "started_at"
        case updatedAt = "updated_at"
    }

    /// What the client tells the user. Unknown covers an operation that has not finished yet and phases this build does not know.
    enum Outcome: Equatable {
        case committed
        case rolledBack
        case recoveryRequired
        case unknown
    }

    var outcome: Outcome {
        switch phase {
        case "committed": .committed
        case "rolled_back", "rejected": .rolledBack
        case "recovery_required": .recoveryRequired
        default: .unknown
        }
    }
}

/// `{"error": {...}}` from rulesd.
struct RulesdErrorBody: Decodable, Sendable {
    struct Body: Decodable, Sendable {
        let code: String
        let message: String
        let detail: String?
    }

    let error: Body
}
