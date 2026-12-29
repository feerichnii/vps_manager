import Foundation
import Observation

/// One line in the deploy journal shown by the wizard and the chain screen.
struct DeployLogLine: Identifiable, Sendable, Equatable {
    enum Status: Sendable, Equatable {
        case running
        case done
        case skipped
        case failed
        case unknown
    }

    let id = UUID()
    let serverName: String
    let step: String
    var status: Status
    var detail: String?
    var remoteOperationID: String?
}

/// Installs or updates the server side of a chain and wires the nodes together.
///
/// Per node: detect architecture → verified `rulesd` (bundled) and `mihomo` (downloaded) → SFTP into a private
/// staging directory → `rulesd install` → remove staging. Then on the chain: `PROXY_URL` on egress nodes,
/// link key on the ingress, `link authorize` on each egress, `link add` on the ingress (fallback group `egress`),
/// `link order` to match the order chosen in the wizard,
/// default route of a fresh ingress → `egress`, and `apply` everywhere. Links of removed egress nodes go last:
/// first the new route must be alive, then `link remove`, a second `apply` on the ingress and `link revoke`.
///
/// Every server-side step is idempotent, so re-running the deploy is also how a broken chain is repaired.
@MainActor
@Observable
final class ChainDeployer {
    private(set) var log: [DeployLogLine] = []
    private(set) var isRunning = false
    private(set) var lastError: String?
    /// The latest deploy, including one that was interrupted by a previous app session.
    private(set) var operation: DeployOperation?
    /// Old egress nodes that may still hold a key of the ingress.
    private(set) var pendingCleanup: [PendingCleanup] = []

    @ObservationIgnored private let pool: SSHConnectionPool
    @ObservationIgnored private let components: ComponentStore
    @ObservationIgnored private let store: OperationStore
    @ObservationIgnored private let pending: PendingCleanupStore
    @ObservationIgnored private let intents: OperationIntentStore
    @ObservationIgnored private var current: DeployOperation?
    @ObservationIgnored private var pendingLoadIssue: String?

    /// Name of the fallback group on the ingress that rules and the default route point to.
    nonisolated static let egressGroup = "egress"
    /// mihomo checks group members every 30 s; the wait covers one full round.
    nonisolated static let liveLinkBudget: TimeInterval = 40

    init(
        pool: SSHConnectionPool, components: ComponentStore = ComponentStore(), store: OperationStore = .standard,
        pending: PendingCleanupStore = .standard, intents: OperationIntentStore = .standard
    ) {
        self.intents = intents
        self.pool = pool
        self.components = components
        self.store = store
        self.pending = pending
        let notRecovered = store.recoverInterrupted()
        let journalReport = store.loadReport()
        operation = journalReport.operations.first
        switch pending.loadState() {
        case .missing:
            pendingCleanup = []
        case .loaded(let items):
            pendingCleanup = items
        case .corrupt(let message):
            pendingCleanup = []
            pendingLoadIssue = "Файл cleanup повреждён: \(message)"
        case .ioError(let message):
            pendingCleanup = []
            pendingLoadIssue = "Файл cleanup недоступен: \(message)"
        }
        // One reason blocks every cleanup mutation; it is checked again at the start of each deploy.
        if let listing = journalReport.listingError {
            pendingLoadIssue = "Каталог журналов установки не читается: \(listing)"
        } else if !journalReport.unreadableFiles.isEmpty {
            pendingLoadIssue = "Часть журналов установки не читается (\(journalReport.unreadableFiles.joined(separator: ", ")))"
        } else if !notRecovered.isEmpty {
            pendingLoadIssue = "Прерванные установки не перезаписаны в журнале: \(notRecovered.joined(separator: "; "))"
        }
        if let issue = pendingLoadIssue {
            lastError = issue + ". Автоматическая очистка ключей отключена до ручной проверки; установка продолжит работать."
        }
    }

    /// Re-reads the local journals: a file fixed by hand lifts the block without restarting the app.
    private func refreshJournalHealth() {
        let notRecovered = store.recoverInterrupted()
        let report = store.loadReport()
        var issue: String?
        if !notRecovered.isEmpty {
            issue = "Прерванные установки не перезаписаны в журнале: \(notRecovered.joined(separator: "; "))"
        }
        if let listing = report.listingError {
            issue = "Каталог журналов установки не читается: \(listing)"
        } else if !report.unreadableFiles.isEmpty {
            issue = "Часть журналов установки не читается (\(report.unreadableFiles.joined(separator: ", ")))"
        }
        switch pending.loadState() {
        case .missing:
            if issue == nil { pendingCleanup = [] }
        case .loaded(let items):
            if issue == nil { pendingCleanup = items }
        case .corrupt(let message):
            issue = issue ?? "Файл cleanup повреждён: \(message)"
        case .ioError(let message):
            issue = issue ?? "Файл cleanup недоступен: \(message)"
        }
        pendingLoadIssue = issue
    }

    struct Outcome: Sendable {
        /// node id → release reported by `rulesd install`.
        var releases: [UUID: String] = [:]
        /// node id → link name assigned on the ingress (egress nodes only).
        var linkNames: [UUID: String] = [:]
    }

    /// - Parameters:
    ///   - proxyURL: value for `PROXY_URL` on egress nodes; nil leaves whatever is there.
    ///   - removeProxy: the user cleared the proxy, so `PROXY_URL` is deleted from the egress nodes.
    func deploy(_ chain: ChainConfig, proxyURL: String?, removeProxy: Bool = false, knownServers: [ServerConfig] = []) async -> Outcome? {
        guard !isRunning else { return nil }
        isRunning = true
        refreshJournalHealth()
        lastError = pendingLoadIssue.map { $0 + ". Автоочистка ключей в этой установке пропущена." }
        log = []
        defer { isRunning = false }

        // Steps of the journal are keyed by server name; two servers with one name would mix their operation IDs.
        let names = ((chain.ingress.map { [$0] } ?? []) + chain.egress).map(\.server.name)
        if let duplicate = Dictionary(grouping: names, by: { $0 }).first(where: { $0.value.count > 1 })?.key {
            lastError = DeployError.duplicateServerName(duplicate).localizedDescription
            return nil
        }

        store.prune()
        current = DeployOperation(
            id: UUID(),
            chainID: chain.id,
            startedAt: .now,
            finishedAt: nil,
            status: .running,
            plannedServers: ((chain.ingress.map { [$0] } ?? []) + chain.egress).map(\.server.name),
            plannedNodes: ((chain.ingress.map { [$0] } ?? []) + chain.egress).map { node in
                DeployOperation.PlannedNode(
                    nodeID: node.id,
                    serverID: node.server.id,
                    serverName: node.server.name,
                    host: node.server.host,
                    port: node.server.port
                )
            },
            steps: []
        )
        // The plan is on disk before any server is touched. A journal that cannot be written blocks the deploy.
        do {
            try persist()
        } catch {
            lastError = "Журнал установки не записан, серверы не менялись: \(describe(error))"
            current = nil
            return nil
        }

        let client = RulesdClient(pool: pool, intents: intents)
        var outcome = Outcome()
        do {
            guard let ingress = chain.ingress else { throw DeployError.noIngress }
            guard !chain.egress.isEmpty else { throw DeployError.noEgress }

            for node in [ingress] + chain.egress {
                outcome.releases[node.id] = try await installNode(node, client: client)
            }

            if let proxyURL, !proxyURL.isEmpty {
                for node in chain.egress {
                    _ = try await step(node.server.name, "PROXY_URL", summary: { $0 }) {
                        let result = try await client.setSecret(name: "PROXY_URL", value: proxyURL, on: node.server)
                        return result.changed ? "обновлён" : "без изменений"
                    }
                }
            } else if removeProxy {
                for node in chain.egress {
                    _ = try await step(node.server.name, "Удалить PROXY_URL", summary: { $0 }) {
                        // Rules that still point to the proxy would make the later `apply` fail with the value already gone.
                        let description = try await client.node(on: node.server)
                        let names = Set(description.outbounds.filter { $0.fromEnv == "PROXY_URL" }.map(\.name))
                        let set = try await client.rules(on: node.server)
                        if names.contains(set.default) || set.rules.contains(where: { names.contains($0.outbound) }) {
                            throw DeployError.proxyInUse(node.server.name)
                        }
                        let result = try await client.unsetSecret(name: "PROXY_URL", on: node.server)
                        return result.changed ? "удалён" : "не был задан"
                    }
                }
            }

            let key = try await step(ingress.server.name, "Ключ связи", summary: { ($0.created ? "создан " : "есть ") + $0.fingerprint }) {
                try await client.linkKeygen(on: ingress.server)
            }

            var usedLinkNames: Set<String> = []
            for node in chain.egress {
                let preferred = node.linkName.flatMap { LinkIdentity.isValid($0) ? $0 : nil }
                let name = preferred.flatMap { usedLinkNames.contains($0) ? nil : $0 }
                    ?? LinkIdentity.allocate(serverID: node.server.id, used: &usedLinkNames)
                usedLinkNames.insert(name)
                outcome.linkNames[node.id] = name
            }

            let ingressLinks = try await client.status(on: ingress.server).links
            for node in chain.egress {
                guard let name = outcome.linkNames[node.id] else { continue }
                if let existing = ingressLinks.first(where: { $0.name == name }),
                   (existing.host != node.server.host || existing.port != node.server.port) {
                    throw DeployError.linkNameConflict(
                        name: name,
                        expected: "\(node.server.host):\(node.server.port)",
                        existing: "\(existing.host):\(existing.port)"
                    )
                }
            }

            for node in chain.egress {
                guard let name = outcome.linkNames[node.id] else { continue }
                let auth = try await step(node.server.name, "Разрешить связь \(name)", summary: { _ in "ключ ingress принят" }) {
                    try await client.linkAuthorize(name: name, publicKey: key.publicKey, on: node.server)
                }
                guard let hostKey = auth.hostKey ?? node.server.hostKey else { throw DeployError.noHostKey(node.server.name) }
                _ = try await step(ingress.server.name, "Связь \(name) → \(node.server.name)", summary: { (added: LinkAdded) in "порт \(added.localPort)" }) {
                    let added = try await client.linkAdd(
                        name: name, egress: node.server, hostKey: hostKey, group: Self.egressGroup, on: ingress.server
                    )
                    guard added.listening else { throw DeployError.linkDown(name) }
                    return added
                }
            }

            let wanted = Set(outcome.linkNames.values)
            let extras = try await client.status(on: ingress.server).links.filter { !wanted.contains($0.name) }

            // The first live member of the group carries the traffic, so the group must follow the order in the wizard.
            let order = chain.egress.compactMap { outcome.linkNames[$0.id] }
            // With a link about to go, the nodes that stay must come first even when only one is left.
            if order.count > 1 || !extras.isEmpty {
                _ = try await step(ingress.server.name, "Порядок egress", summary: { (ordered: LinkOrdered) in
                    (ordered.changed ? "изменён: " : "без изменений: ") + ordered.members.joined(separator: " → ")
                }) {
                    try await client.linkOrder(group: Self.egressGroup, members: order, on: ingress.server)
                }
            }

            // A fresh ingress sends everything to `direct`; in a chain the default is the egress group.
            _ = try await step(ingress.server.name, "Маршрут по умолчанию", summary: { $0 }) {
                let rules = try await client.rules(on: ingress.server)
                guard rules.rules.isEmpty, rules.default == "direct" else { return "не трогаем: уже настроен" }
                _ = try await client.replaceRules(
                    RulesReplacement(default: Self.egressGroup, rules: []), ifRevision: rules.revision, on: ingress.server
                )
                return "всё остальное → \(Self.egressGroup)"
            }

            for node in chain.egress + [ingress] {
                try await applyNode(node, client: client)
            }

            // Egress nodes removed from the chain. mihomo learns about a new link only from the `apply` above, so the
            // check for another live route comes after it. Until the check passes the old link keeps working.
            if !extras.isEmpty, let issue = pendingLoadIssue {
                // Removing a link needs the cleanup journal (the key on the old node must not be forgotten).
                // Without a trustworthy journal the old links stay; everything else is applied.
                append(ingress.server.name, "Убрать старые связи", status: .skipped, detail: "пропущено: \(issue)")
                try persist()
            } else if !extras.isEmpty {
                _ = try await step(ingress.server.name, "Проверить оставшийся маршрут", summary: { "работает " + $0 }) {
                    try await self.waitForLiveLink(wanted, client: client, on: ingress.server)
                }
                // Recorded before the link goes: a failure later on must not lose track of the key on the old node.
                try rememberKeys(of: extras, servers: knownServers)
                for link in extras {
                    _ = try await step(ingress.server.name, "Убрать связь \(link.name)", summary: { _ in "удалена" }) {
                        try await client.linkRemove(name: link.name, on: ingress.server)
                    }
                }
                try await applyNode(ingress, client: client)
            }
            if pendingLoadIssue == nil {
                try await revokePendingKeys(client: client, servers: knownServers, wanted: chain.egress.compactMap { node in
                    outcome.linkNames[node.id].map { LinkRemoval.Target(linkName: $0, host: node.server.host, port: node.server.port) }
                })
            }
            do {
                try persist(.succeeded)
            } catch {
                markUnknown("установка на серверах прошла, но журнал не записан: \(describe(error))")
                return nil
            }
            return outcome
        } catch {
            lastError = describe(error)
            do {
                // reconcile() picks up only interrupted and unknown deploys.
                try persist(log.last?.status == .unknown ? .unknown : .failed)
            } catch {
                markUnknown(describe(error) + ". Журнал после сбоя не записан.")
            }
            return nil
        }
    }

    private func applyNode(_ node: ChainConfig.Node, client: RulesdClient) async throws {
        _ = try await step(node.server.name, RecoveryPlan.applyStep, summary: { $0 }) {
            let result = try await client.apply(on: node.server) { operationID in
                try await self.rememberRemoteOperationID(operationID)
            }
            if let id = result.operationID, !log.isEmpty {
                log[log.count - 1].remoteOperationID = id
            }
            let warnings = result.warnings.isEmpty ? "" : " · " + result.warnings.joined(separator: "; ")
            return result.outcome + warnings
        }
    }

    private func rememberRemoteOperationID(_ operationID: String) throws {
        guard !log.isEmpty else { return }
        log[log.count - 1].remoteOperationID = operationID
        try persist()
    }

    /// Waits until mihomo on the ingress reports one of `wanted` alive and returns its name. The first check runs
    /// right after a restart, so an empty or negative answer is asked again for a while.
    private func waitForLiveLink(_ wanted: Set<String>, client: RulesdClient, on ingress: ServerConfig) async throws -> String {
        let deadline = Date().addingTimeInterval(Self.liveLinkBudget)
        while true {
            let links = try await client.status(on: ingress).links
            if let name = LinkRemoval.liveLink(links, keeping: wanted) { return name }
            guard Date() < deadline else { throw DeployError.noAlternativeRoute }
            try await Task.sleep(for: .seconds(3))
        }
    }

    private func rememberKeys(of links: [NodeStatus.Link], servers: [ServerConfig]) throws {
        guard pendingLoadIssue == nil else { throw DeployError.cleanupJournalUnavailable(pendingLoadIssue ?? "") }
        let items = links.map { link in
            PendingCleanup(
                linkName: link.name, host: link.host, port: link.port,
                serverName: servers.first { $0.host == link.host && $0.port == link.port }?.name ?? link.host
            )
        }
        let ids = Set(items.map(\.id))
        try savePending(pendingCleanup.filter { !ids.contains($0.id) } + items)
    }

    /// Revokes our key on nodes that left the chain, now or earlier. The new route already works, so a node that does
    /// not answer (often it is simply gone) does not fail the deploy: it stays on the list and is asked again next time.
    /// `wanted`: links of this chain; their keys are in use and must stay.
    private func revokePendingKeys(client: RulesdClient, servers: [ServerConfig], wanted: [LinkRemoval.Target]) async throws {
        guard pendingLoadIssue == nil else { throw DeployError.cleanupJournalUnavailable(pendingLoadIssue ?? "") }
        let items = LinkRemoval.stillPending(pendingCleanup, wanted: wanted)
        try savePending(items)
        for item in items {
            append(item.serverName, "Отозвать ключ \(item.linkName)", status: .running, detail: nil)
            try persist()
            do {
                guard let server = servers.first(where: { $0.host == item.host && $0.port == item.port }) else {
                    throw DeployError.serverUnknown
                }
                let revoked = try await revokeIfOurs(item.linkName, on: server, client: client)
                finishLast(.done, detail: revoked?.summary ?? "уже отозван")
            } catch {
                finishLast(.skipped, detail: "не отозван, повторим при следующей установке: \(describe(error))")
            }
            if log.last?.status == .done { try savePending(pendingCleanup.filter { $0.id != item.id }) }
            try persist()
        }
    }

    /// nil when the node no longer lists the key.
    private func revokeIfOurs(_ linkName: String, on server: ServerConfig, client: RulesdClient) async throws -> LinkRevoked? {
        let status = try await client.status(on: server)
        guard LinkRemoval.ownsManagedKey(authorized: status.authorized, linkName: linkName) else { return nil }
        return try await client.linkRevoke(name: linkName, on: server)
    }

    /// The user says the old node is gone or was cleaned by hand. Nothing is changed on any server.
    func forgetPendingCleanup() {
        guard !isRunning else { return }
        do {
            try savePending([])
        } catch {
            lastError = "Список неотозванных ключей не изменён: \(describe(error))"
        }
    }

    private func savePending(_ items: [PendingCleanup]) throws {
        guard pendingLoadIssue == nil else { throw DeployError.cleanupJournalUnavailable(pendingLoadIssue ?? "") }
        guard items != pendingCleanup else { return }
        try pending.save(items)
        pendingCleanup = items
    }

    /// Called on launch: an interrupted deploy is compared with the servers. It is not resumed automatically.
    func reconcile(_ chain: ChainConfig) async {
        let client = RulesdClient(pool: pool, intents: intents)
        guard var record = operation, record.chainID == chain.id,
              record.status == .interrupted || record.status == .unknown else {
            await resolveLeftoverIntents(chain, client: client)
            return
        }
        var parts: [String] = []
        let nodes = (chain.ingress.map { [$0] } ?? []) + chain.egress
        let planned = record.plannedNodes.isEmpty ? record.plannedServers.map { name in
            DeployOperation.PlannedNode(nodeID: UUID(), serverID: UUID(), serverName: name, host: "", port: 0)
        } : record.plannedNodes

        var unresolved = 0
        for item in planned {
            let label = item.serverName
            guard let node = resolveNode(item, in: nodes) else {
                parts.append("\(label): узел не найден (возможна смена плана); его шаги остаются непроверенными")
                unresolved += record.steps.filter { $0.server == label && $0.state == .unknown }.count
                continue
            }

            if !item.host.isEmpty && item.port > 0 && (item.host != node.server.host || item.port != node.server.port) {
                parts.append("\(label): конфликт идентичности (ожидался \(item.host):\(item.port), сейчас \(node.server.host):\(node.server.port)); шаги не проверялись")
                unresolved += record.steps.filter { $0.server == label }.count
                continue
            }

            var checks: [String] = []
            // Each step with a server-side ID gets its own verified state; the journal keeps it.
            for index in record.steps.indices where record.steps[index].server == label {
                guard let operationID = record.steps[index].remoteOperationID else { continue }
                guard let status = try? await client.operation(operationID, on: node.server).operation else {
                    checks.append("operation \(operationID): сервер не ответил")
                    unresolved += 1
                    continue
                }
                checks.append(operationSummary(status, id: operationID))
                switch status.outcome {
                case .committed where status.finished:
                    record.steps[index].state = .done
                    record.steps[index].detail = "подтверждено сверкой"
                case .rolledBack where status.finished:
                    record.steps[index].state = .failed
                    record.steps[index].detail = "откат на сервере (\(status.phase))"
                case .recoveryRequired:
                    record.steps[index].state = .failed
                    record.steps[index].detail = "нужно ручное восстановление (docs/RECOVERY.md)"
                default:
                    record.steps[index].state = .unknown
                    unresolved += 1
                }
            }
            // Steps without a server-side ID (uploads, link add, secrets) cannot be proven from here.
            unresolved += record.steps.filter { $0.server == label && $0.remoteOperationID == nil && $0.state == .unknown }.count

            // Mutations this app started earlier whose answer never came back.
            switch client.intents.load() {
            case .loaded(let intents):
                for intent in intents where intent.serverID == node.server.id {
                    if let text = await client.resolvePending(intent, on: node.server) {
                        checks.append(text)
                    } else {
                        checks.append("\(intent.kind) \(intent.id): исход неизвестен")
                        unresolved += 1
                    }
                }
            case .unreadable(let why):
                checks.append("список операций с неизвестным исходом не читается: \(why)")
                unresolved += 1
            }

            if let status = try? await client.status(on: node.server) {
                checks.append("runtime \(status.runtimeState.rawValue)")
            } else {
                checks.append("runtime: сервер не ответил")
            }
            parts.append("\(label): " + checks.joined(separator: ", "))
        }
        let verdict = unresolved == 0
            ? "Все шаги с серверным ID сверены; повторная установка безопасна."
            : "Непроверенных шагов: \(unresolved). Повторная установка допустима (шаги идемпотентны), но результат прежней остаётся неизвестным."
        record.reconcileNote = "Сверка: " + parts.joined(separator: "; ") + ". " + verdict
        guard !isRunning, operation?.id == record.id else { return } // a new deploy started meanwhile
        do {
            try store.save(record)
            operation = record
        } catch {
            lastError = "Сверка прерванной установки не записана: \(describe(error))"
        }
    }

    /// Outcomes lost outside an interrupted deploy: a timed-out apply of a failed deploy, or one from the rules editor.
    private func resolveLeftoverIntents(_ chain: ChainConfig, client: RulesdClient) async {
        var parts: [String] = []
        switch client.intents.load() {
        case .unreadable(let why):
            parts.append("список не читается: \(why)")
        case .loaded(let intents):
            for intent in intents {
                guard let node = chain.nodes.first(where: { $0.server.id == intent.serverID }) else { continue }
                let text = await client.resolvePending(intent, on: node.server)
                    ?? "\(intent.kind) \(intent.id): исход по-прежнему неизвестен"
                parts.append("\(node.server.name): \(text)")
            }
        }
        guard !parts.isEmpty, !isRunning else { return }
        let note = "Операции с потерянным ответом: " + parts.joined(separator: "; ") + "."
        lastError = [lastError, note].compactMap { $0 }.joined(separator: " ")
    }

    /// Identity first; the display name only for journals written before identities were recorded, and only
    /// when it is unambiguous.
    private func resolveNode(_ planned: DeployOperation.PlannedNode, in nodes: [ChainConfig.Node]) -> ChainConfig.Node? {
        if let byNodeID = nodes.first(where: { $0.id == planned.nodeID }) { return byNodeID }
        if let byServerID = nodes.first(where: { $0.server.id == planned.serverID }) { return byServerID }
        guard planned.host.isEmpty else { return nil } // a modern journal whose node is gone
        let byName = nodes.filter { $0.server.name == planned.serverName }
        return byName.count == 1 ? byName[0] : nil
    }

    private func operationSummary(_ status: OperationStatus, id: String) -> String {
        switch status.outcome {
        case .committed:
            return "operation \(id): подтверждена"
        case .rolledBack:
            return "operation \(id): откат (\(status.phase))"
        case .recoveryRequired:
            return "operation \(id): требуется recovery"
        case .unknown:
            return "operation \(id): неизвестно (\(status.phase))"
        }
    }

    private func markUnknown(_ message: String) {
        lastError = message
        guard var record = current else { return }
        record.status = .unknown
        record.finishedAt = .now
        if !log.isEmpty, log[log.count - 1].status == .running || log[log.count - 1].status == .done {
            log[log.count - 1].status = .unknown
        }
        record.steps = log.map { line in
            DeployOperation.Step(
                server: line.serverName, title: line.step, state: line.status.journalState,
                detail: line.detail, remoteOperationID: line.remoteOperationID
            )
        }
        current = record
        operation = record
        try? store.save(record)
    }

    // MARK: - Steps

    private func installNode(_ node: ChainConfig.Node, client: RulesdClient) async throws -> String {
        let server = node.server
        let uploader = RemoteUploader(pool: pool)
        let components = components
        let pool = pool

        let arch = try await step(server.name, "Архитектура", summary: { $0.rawValue }) {
            let uname = try await pool.run("uname -m", on: server, timeout: 20)
            guard let arch = ServerArch(uname: uname.stdout) else {
                throw ComponentError.unsupportedArch(uname.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return arch
        }
        let rulesd = try await step(server.name, "rulesd", summary: { $0.version }) { try components.rulesd(for: arch) }
        let rulesdSHA = ComponentStore.sha256(rulesd.data)

        // Identity of the installed binaries is checked before any download. A current node needs neither GitHub nor the cache.
        if let expected = components.expectedMihomoBinarySHA256(for: arch),
           let installed = try? await client.version(on: server),
           InstallIdentity.isCurrent(installed, role: node.role.rawValue, rulesdSHA256: rulesdSHA, mihomoSHA256: expected) {
            append(server.name, "Установка", status: .skipped, detail: "уже актуально: \(installed.rulesd) / \(installed.mihomo)")
            try persist()
            return "\(installed.rulesd)_\(installed.mihomo)"
        }

        let mihomo = try await step(server.name, "mihomo", summary: { $0.version }) { try await components.mihomo(for: arch) }
        let mihomoBinarySHA = components.expectedMihomoBinarySHA256(for: arch)

        try? await uploader.collectGarbage(on: server)
        let staging = try await step(server.name, "Каталог для загрузки", summary: { $0.path }) {
            try await uploader.makeStagingDirectory(on: server)
        }
        let rulesdPath = try staging.file("rulesd")
        let archivePath = try staging.file("mihomo.gz")
        let mihomoPath = try staging.file("mihomo")
        append(server.name, "Загрузка", status: .running, detail: nil)
        try persist()
        do {
            try await uploader.upload(rulesd.data, to: rulesdPath, mode: "0755", on: server) { [weak self] fraction in
                Task { @MainActor in self?.updateLast(detail: "rulesd \(Int(fraction * 100))%") }
            }
            try await uploader.upload(mihomo.data, to: archivePath, mode: "0644", on: server) { [weak self] fraction in
                Task { @MainActor in self?.updateLast(detail: "mihomo \(Int(fraction * 100))%") }
            }
            try await Self.requireRemoteDigest(uploader, rulesdPath, rulesdSHA, name: "rulesd", on: server)
            try await Self.requireRemoteDigest(uploader, archivePath, ComponentStore.sha256(mihomo.data), name: "mihomo.gz", on: server)
            let unpack = try await pool.run(
                "gunzip -f \(shellQuote(archivePath)) && chmod 0755 \(shellQuote(mihomoPath))",
                on: server, timeout: 60
            )
            guard unpack.succeeded else { throw UploadError.remote(unpack.combinedOutput) }
            if let mihomoBinarySHA {
                try await Self.requireRemoteDigest(uploader, mihomoPath, mihomoBinarySHA, name: "mihomo", on: server)
            }
            finishLast(.done, detail: "rulesd \(rulesd.version), mihomo \(mihomo.version)")
            try persist()

            let installed = try await step(
                server.name, "Установка (\(node.role.title))",
                summary: { $0.changed ? "релиз \($0.release)" : "без изменений" }
            ) {
                try await client.install(
                    role: node.role, releaseDirectory: staging.path, binary: rulesdPath,
                    rulesdSHA256: rulesdSHA, mihomoSHA256: mihomoBinarySHA, on: server
                )
            }
            try await finishCleanup(uploader, staging, on: server)
            return installed.release
        } catch {
            if log.last?.status == .running { finishLast(.failed, detail: describe(error)) }
            try? persist()
            try? await uploader.cleanup(staging, on: server)
            throw error
        }
    }

    /// A leftover staging directory is recorded. The install itself already succeeded, so the deploy continues.
    private func finishCleanup(_ uploader: RemoteUploader, _ staging: StagingHandle, on server: ServerConfig) async throws {
        do {
            try await uploader.cleanup(staging, on: server)
        } catch {
            append(server.name, "Очистка", status: .failed, detail: staging.path + ": " + describe(error))
            try persist()
        }
    }

    /// The uploaded file must still match what was verified on the Mac. A mismatch is not executed.
    private static func requireRemoteDigest(
        _ uploader: RemoteUploader, _ path: String, _ expected: String, name: String, on server: ServerConfig
    ) async throws {
        let got = try await uploader.remoteSHA256(path, on: server)
        guard got == expected else { throw ComponentError.checksumMismatch(name) }
    }

    /// Runs one journal step: a line appears as «running», then turns «done» with `summary(result)` or «failed».
    private func step<T>(
        _ server: String,
        _ title: String,
        summary: (T) -> String?,
        _ work: () async throws -> T
    ) async throws -> T {
        append(server, title, status: .running, detail: nil)
        // The running step is on disk before the remote call. If this write fails, the call is not made.
        try persist()
        do {
            let value = try await work()
            let text = summary(value)
            finishLast(.done, detail: (text?.isEmpty ?? true) ? nil : text)
            do {
                try persist()
            } catch {
                markUnknown("шаг «\(title)» выполнен, но журнал не записан: \(describe(error))")
                throw error
            }
            return value
        } catch {
            if log.last?.status != .unknown {
                // A lost answer is not a failure: the server may have done the work. The journal says "unknown"
                // and the next launch asks the server by operation ID.
                let lost = (error as? RulesdError)?.kind == .timeout
                finishLast(lost ? .unknown : .failed, detail: describe(error))
                try? persist()
            }
            throw error
        }
    }

    private func append(_ server: String, _ step: String, status: DeployLogLine.Status, detail: String?) {
        log.append(DeployLogLine(serverName: server, step: step, status: status, detail: detail))
    }

    private func finishLast(_ status: DeployLogLine.Status, detail: String?) {
        guard !log.isEmpty else { return }
        log[log.count - 1].status = status
        if let detail { log[log.count - 1].detail = detail }
    }

    /// Mirrors the in-memory log into the operation and writes it to disk. Throws: a lost journal is not ignored.
    private func persist(_ status: DeployOperation.Status? = nil) throws {
        guard var record = current else { return }
        if let status {
            record.status = status
            record.finishedAt = .now
        }
        record.steps = log.map { line in
            DeployOperation.Step(
                server: line.serverName, title: line.step, state: line.status.journalState,
                detail: line.detail, remoteOperationID: line.remoteOperationID
            )
        }
        current = record
        operation = record
        try store.save(record)
    }

    private func updateLast(detail: String) {
        guard !log.isEmpty else { return }
        log[log.count - 1].detail = detail
    }
}

private extension DeployLogLine.Status {
    var journalState: DeployOperation.StepState {
        switch self {
        case .running: .running
        case .done: .done
        case .skipped: .skipped
        case .failed: .failed
        case .unknown: .unknown
        }
    }
}

enum DeployError: LocalizedError {
    case noIngress
    case noEgress
    case noHostKey(String)
    case linkDown(String)
    case noAlternativeRoute
    case serverUnknown
    case proxyInUse(String)
    case linkNameConflict(name: String, expected: String, existing: String)
    case duplicateServerName(String)
    case cleanupJournalUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .noIngress: "В цепочке нет ingress"
        case .noEgress: "В цепочке нет ни одного egress"
        case .noHostKey(let name): "Для \(name) не известен ключ сервера: подключитесь к нему один раз и подтвердите ключ"
        case .proxyInUse(let name): "Прокси на \(name) не удалён: правила этого узла ещё направляют трафик через него. Измените правила egress и повторите установку."
        case .linkDown(let name): "Связь \(name) создана, но порт на ingress не открылся: смотрите журнал selfvpn-link@\(name)"
        case .noAlternativeRoute: "Старая связь оставлена: ни один egress из цепочки пока не проходит проверку mihomo. Остальные изменения применены. Проверьте оставшиеся egress и повторите установку."
        case .serverUnknown: "сервера нет в приложении"
        case .linkNameConflict(let name, let expected, let existing):
            "Имя связи \(name) уже занято другим узлом (\(existing), ожидался \(expected)). " +
            "Это конфликт идентичности: откройте мастер цепочки, пересохраните и повторите установку."
        case .duplicateServerName(let name):
            "В цепочке два сервера с именем «\(name)». Журнал установки различает серверы по имени: переименуйте один из них."
        case .cleanupJournalUnavailable(let detail):
            "Автоочистка временно отключена: локальный журнал cleanup не читается. " +
            "Проверьте файл pending-cleanup.json вручную и повторите установку. Детали: \(detail)"
        }
    }
}
