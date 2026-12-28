import Foundation
import Observation

/// One line in the deploy journal shown by the wizard and the chain screen.
struct DeployLogLine: Identifiable, Sendable, Equatable {
    enum Status: Sendable, Equatable {
        case running
        case done
        case skipped
        case failed
    }

    let id = UUID()
    let serverName: String
    let step: String
    var status: Status
    var detail: String?
}

/// Installs or updates the server side of a chain and wires the nodes together.
///
/// Per node: detect architecture → verified `rulesd` (bundled) and `mihomo` (downloaded) → SFTP into a private
/// staging directory → `rulesd install` → remove staging. Then on the chain: `PROXY_URL` on egress nodes,
/// link key on the ingress, `link authorize` on each egress, `link add` on the ingress (fallback group `egress`),
/// `link order` to match the order chosen in the wizard,
/// default route of a fresh ingress → `egress`, and `apply` everywhere.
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

    @ObservationIgnored private let pool: SSHConnectionPool
    @ObservationIgnored private let components: ComponentStore
    @ObservationIgnored private let store: OperationStore
    @ObservationIgnored private var current: DeployOperation?

    /// Name of the fallback group on the ingress that rules and the default route point to.
    nonisolated static let egressGroup = "egress"

    init(pool: SSHConnectionPool, components: ComponentStore = ComponentStore(), store: OperationStore = .standard) {
        self.pool = pool
        self.components = components
        self.store = store
        store.recoverInterrupted()
        operation = store.loadAll().first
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
    func deploy(_ chain: ChainConfig, proxyURL: String?, removeProxy: Bool = false) async -> Outcome? {
        guard !isRunning else { return nil }
        isRunning = true
        lastError = nil
        log = []
        defer { isRunning = false }

        store.prune()
        current = DeployOperation(
            id: UUID(),
            chainID: chain.id,
            startedAt: .now,
            finishedAt: nil,
            status: .running,
            plannedServers: ((chain.ingress.map { [$0] } ?? []) + chain.egress).map(\.server.name),
            steps: []
        )
        persist()

        let client = RulesdClient(pool: pool)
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

            for (index, node) in chain.egress.enumerated() {
                let name = node.linkName ?? "egress-\(index + 1)"
                outcome.linkNames[node.id] = name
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

            // Egress nodes removed from the chain: drop their links on the ingress (the old egress may be gone,
            // so its authorized key is left for the user to revoke from that server if it still exists).
            let wanted = Set(outcome.linkNames.values)
            if let status = try? await client.status(on: ingress.server) {
                for link in status.links where !wanted.contains(link.name) {
                    _ = try await step(ingress.server.name, "Убрать связь \(link.name)", summary: { _ in "удалена" }) {
                        try await client.linkRemove(name: link.name, on: ingress.server)
                    }
                }
            }

            // The first live member of the group carries the traffic, so the group must follow the order in the wizard.
            let order = chain.egress.compactMap { outcome.linkNames[$0.id] }
            if order.count > 1 {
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
                _ = try await step(node.server.name, RecoveryPlan.applyStep, summary: { $0 }) {
                    let result = try await client.apply(on: node.server)
                    let warnings = result.warnings.isEmpty ? "" : " · " + result.warnings.joined(separator: "; ")
                    return result.outcome + warnings
                }
            }
            persist(.succeeded)
            return outcome
        } catch {
            lastError = describe(error)
            persist(.failed)
            return nil
        }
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
            return "\(installed.rulesd)_\(installed.mihomo)"
        }

        let mihomo = try await step(server.name, "mihomo", summary: { $0.version }) { try await components.mihomo(for: arch) }
        let mihomoBinarySHA = components.expectedMihomoBinarySHA256(for: arch)

        let staging = try await step(server.name, "Каталог для загрузки", summary: { $0 }) {
            try await uploader.makeStagingDirectory(on: server)
        }
        append(server.name, "Загрузка", status: .running, detail: nil)
        do {
            try await uploader.upload(rulesd.data, to: staging + "/rulesd", mode: "0755", on: server) { [weak self] fraction in
                Task { @MainActor in self?.updateLast(detail: "rulesd \(Int(fraction * 100))%") }
            }
            try await uploader.upload(mihomo.data, to: staging + "/mihomo.gz", mode: "0644", on: server) { [weak self] fraction in
                Task { @MainActor in self?.updateLast(detail: "mihomo \(Int(fraction * 100))%") }
            }
            try await Self.requireRemoteDigest(uploader, staging + "/rulesd", rulesdSHA, name: "rulesd", on: server)
            try await Self.requireRemoteDigest(uploader, staging + "/mihomo.gz", ComponentStore.sha256(mihomo.data), name: "mihomo.gz", on: server)
            let unpack = try await pool.run(
                "gunzip -f \(shellQuote(staging + "/mihomo.gz")) && chmod 0755 \(shellQuote(staging + "/mihomo"))",
                on: server, timeout: 60
            )
            guard unpack.succeeded else { throw UploadError.remote(unpack.combinedOutput) }
            if let mihomoBinarySHA {
                try await Self.requireRemoteDigest(uploader, staging + "/mihomo", mihomoBinarySHA, name: "mihomo", on: server)
            }
            finishLast(.done, detail: "rulesd \(rulesd.version), mihomo \(mihomo.version)")

            let installed = try await step(
                server.name, "Установка (\(node.role.title))",
                summary: { $0.changed ? "релиз \($0.release)" : "без изменений" }
            ) {
                try await client.install(
                    role: node.role, releaseDirectory: staging, binary: staging + "/rulesd",
                    rulesdSHA256: rulesdSHA, mihomoSHA256: mihomoBinarySHA, on: server
                )
            }
            await uploader.cleanup(staging, on: server)
            return installed.release
        } catch {
            if log.last?.status == .running { finishLast(.failed, detail: describe(error)) }
            await uploader.cleanup(staging, on: server)
            throw error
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
        do {
            let value = try await work()
            let text = summary(value)
            finishLast(.done, detail: (text?.isEmpty ?? true) ? nil : text)
            return value
        } catch {
            finishLast(.failed, detail: describe(error))
            throw error
        }
    }

    private func append(_ server: String, _ step: String, status: DeployLogLine.Status, detail: String?) {
        log.append(DeployLogLine(serverName: server, step: step, status: status, detail: detail))
        persist()
    }

    private func finishLast(_ status: DeployLogLine.Status, detail: String?) {
        guard !log.isEmpty else { return }
        log[log.count - 1].status = status
        if let detail { log[log.count - 1].detail = detail }
        persist()
    }

    /// Mirrors the in-memory log into the operation and writes it to disk. Progress updates skip this on purpose.
    private func persist(_ status: DeployOperation.Status? = nil) {
        guard var record = current else { return }
        if let status {
            record.status = status
            record.finishedAt = .now
        }
        record.steps = log.map { line in
            DeployOperation.Step(server: line.serverName, title: line.step, state: line.status.journalState, detail: line.detail)
        }
        current = record
        operation = record
        try? store.save(record)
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
        }
    }
}

enum DeployError: LocalizedError {
    case noIngress
    case noEgress
    case noHostKey(String)
    case linkDown(String)
    case proxyInUse(String)

    var errorDescription: String? {
        switch self {
        case .noIngress: "В цепочке нет ingress"
        case .noEgress: "В цепочке нет ни одного egress"
        case .noHostKey(let name): "Для \(name) не известен ключ сервера: подключитесь к нему один раз и подтвердите ключ"
        case .proxyInUse(let name): "Прокси на \(name) не удалён: правила этого узла ещё направляют трафик через него. Измените правила egress и повторите установку."
        case .linkDown(let name): "Связь \(name) создана, но порт на ingress не открылся: смотрите журнал selfvpn-link@\(name)"
        }
    }
}
