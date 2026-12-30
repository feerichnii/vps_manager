import SwiftData
import SwiftUI

/// The «Цепочка» screen: status of every link, the tunnel switch for Surge, deploy journal and rule editors.
struct ChainView: View {
    @Environment(AppServices.self) private var services
    @AppStorage(TrafficProbe.enabledKey) private var trafficProbeEnabled = true
    @Environment(\.modelContext) private var context
    @Query(sort: \Chain.createdAt) private var chains: [Chain]
    @Query private var nodes: [ChainNode]
    @Query private var servers: [Server]

    @State private var showWizard = false
    @State private var editRole: ChainRole = .ingress
    @State private var editEgressIndex = 0
    @State private var confirmUninstall = false
    @State private var confirmForget = false
    @State private var error: String?

    private var chain: Chain? { chains.first }
    private var config: ChainConfig? { chain?.config(nodes: nodes, servers: servers) }

    var body: some View {
        Group {
            if let chain, let config {
                ScrollView {
                    // Two columns when the window is wide, one long column when it is not.
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: Theme.spacing) {
                            VStack(alignment: .leading, spacing: Theme.spacing) {
                                statusBanner(config)
                                ChainDiagram(config: config)
                                tunnelPanel(chain, config)
                            }
                            VStack(alignment: .leading, spacing: Theme.spacing) {
                                deployPanel(config)
                                rulesPanel(config)
                            }
                        }
                        VStack(alignment: .leading, spacing: Theme.spacing) {
                            statusBanner(config)
                            ChainDiagram(config: config)
                            tunnelPanel(chain, config)
                            deployPanel(config)
                            rulesPanel(config)
                        }
                    }
                    .padding(Theme.spaceXL)
                    .frame(maxWidth: 1100, alignment: .leading)
                }
                .navigationTitle(chain.name)
                .toolbar {
                    ToolbarItemGroup {
                        Button {
                            services.chainStatus.refreshNow()
                        } label: {
                            Label("Обновить", systemImage: "arrow.clockwise")
                        }
                        Button {
                            showWizard = true
                        } label: {
                            Label("Изменить цепочку", systemImage: "slider.horizontal.3")
                        }
                        .disabled(services.deployer.isRunning)
                        .help(services.deployer.isRunning ? "Дождитесь окончания установки" : "Изменить цепочку")
                        Menu {
                            Button("Удалить серверную часть с узлов…", role: .destructive) { confirmUninstall = true }
                            Button("Забыть цепочку в приложении…", role: .destructive) { confirmForget = true }
                        } label: {
                            Label("Ещё", systemImage: "ellipsis.circle")
                        }
                        .disabled(services.deployer.isRunning)
                    }
                }
                .sheet(isPresented: $showWizard) {
                    ChainWizard(chain: chain, onProxyFailure: proxyFailed) { _ in deploy() }
                }
                .confirmationDialog(
                    "Удалить серверную часть со всех узлов?",
                    isPresented: $confirmUninstall
                ) {
                    Button("Удалить (rulesd uninstall --purge)", role: .destructive) { uninstall(config) }
                } message: {
                    Text("Остановит mihomo и связи, удалит /etc/selfvpn, /var/lib/selfvpn и пользователей selfvpn. Правила будут потеряны.")
                }
                .confirmationDialog(
                    "Забыть цепочку «\(chain.name)»?",
                    isPresented: $confirmForget,
                    titleVisibility: .visible
                ) {
                    Button("Забыть", role: .destructive) { forget(chain) }
                } message: {
                    Text("Туннель выключится, а настройки цепочки и адрес прокси удалятся с этого Mac. Серверная часть на узлах останется и продолжит работать.")
                }
            } else {
                PanelEmptyState(
                    title: "Цепочка не настроена",
                    message: "Mac → ingress → egress: Surge отправляет трафик в локальный порт, приложение держит SSH-туннель до ingress, а правила на узлах решают, куда идёт каждый сайт.",
                    systemImage: "point.3.connected.trianglepath.dotted"
                ) {
                    Button("Создать цепочку…") { showWizard = true }
                        .buttonStyle(.borderedProminent)
                        .padding(.top, 6)
                }
                .padding(40)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("Цепочка")
                .sheet(isPresented: $showWizard) {
                    ChainWizard(chain: nil, onProxyFailure: proxyFailed) { _ in deploy() }
                }
            }
        }
        .errorAlert(message: $error)
    }

    // MARK: Panels

    @ViewBuilder
    private func statusBanner(_ config: ChainConfig) -> some View {
        let health = services.chainHealth
        let tunnel = services.tunnel.state
        switch health {
        case .ok:
            NoticeBanner(health: .normal, title: "Цепочка работает", message: activeLine) { tunnelToggle(config) }
                .accessibilityLabel(ChainPresentation.bannerLabel(title: "Цепочка работает", message: activeLine))
        case .degraded(let why):
            NoticeBanner(health: .warning, title: "Цепочка работает с оговорками", message: ChainPresentation.withPending(why, pending: services.chainStatus.pendingChanges)) { tunnelToggle(config) }
                .accessibilityLabel(ChainPresentation.bannerLabel(title: "Цепочка работает с оговорками", message: why))
        case .down(let why):
            NoticeBanner(health: .critical, title: "Цепочка не работает", message: ChainPresentation.withPending(why, pending: services.chainStatus.pendingChanges)) { tunnelToggle(config) }
                .accessibilityLabel(ChainPresentation.bannerLabel(title: "Цепочка не работает", message: why))
        case .off:
            NoticeBanner(health: .neutral, title: "Туннель выключен", message: ChainPresentation.withPending("Трафик через цепочку не идёт. Включите туннель, чтобы начать.", pending: services.chainStatus.pendingChanges)) {
                tunnelToggle(config)
            }
            .accessibilityLabel("Туннель выключен")
        case .unknown:
            let unknown = services.chainStatus.unknownBanner(tunnel: tunnel, networkAvailable: services.tunnel.networkAvailable)
            NoticeBanner(health: .neutral, title: unknown.title, message: ChainPresentation.withPending(unknown.message, pending: services.chainStatus.pendingChanges)) { tunnelToggle(config) }
                .accessibilityLabel("Состояние цепочки неизвестно")
        }
    }

    private var activeLine: String? {
        var parts: [String] = []
        if let active = services.chainStatus.activeEgress { parts.append("трафик идёт через \(active.member)") }
        let pending = services.chainStatus.pendingChanges
        if pending > 0 { parts.append("не применено: \(pending)") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func tunnelToggle(_ config: ChainConfig) -> some View {
        Toggle(isOn: Binding(
            get: { services.tunnel.state.isRunning },
            set: { on in on ? services.startTunnel(config) : services.tunnel.stop() }
        )) {
            Text("Туннель")
        }
        .toggleStyle(.switch)
        .accessibilityLabel("Туннель цепочки")
    }

    private func tunnelPanel(_ chain: Chain, _ config: ChainConfig) -> some View {
        SectionCard(title: "Туннель для Surge", systemImage: "network") {
            HStack(spacing: 24) {
                LabeledContent("Состояние", value: services.tunnel.state.title)
                LabeledContent("Порт", value: "127.0.0.1:\(chain.localSocksPort)")
                LabeledContent("Соединений", value: "\(services.tunnel.activeConnections)")
            }
            Toggle(isOn: Binding(
                get: { chain.tunnelAsService },
                set: { on in
                    services.requestTunnelAsService(on, chain: chain)
                    try? context.save()
                }
            )) {
                Text("Работать как служба")
            }
            .toggleStyle(.switch)
            Text("Туннель живёт в LaunchAgent и переживает закрытие приложения. Служба входит на ingress тем же ключом, что и приложение; ключ на диск не копируется.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let notice = services.tunnel.serviceNotice {
                StateRow(health: .warning, text: notice)
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(layerRows(config).enumerated()), id: \.offset) { _, row in
                    StateRow(health: row.health, text: "\(row.name): \(row.text)")
                }
            }
            HStack {
                Button("Проверить трафик сейчас") { Task { await services.tunnel.probeTraffic() } }
                    .disabled(!services.tunnel.state.isUp || !trafficProbeEnabled)
                Text(trafficProbeEnabled
                     ? "Отдельный HTTPS-запрос на cloudflare.com через локальный порт: туннель, ingress, связь, egress. Пользовательский трафик не используется. Выключить можно в Настройках → Безопасность."
                     : "Внешняя проверка выключена: приложение не обращается к проверочному адресу.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if case .reconnecting(let why) = services.tunnel.state {
                StateRow(health: .warning, text: why)
            }
            if case .failed(let why) = services.tunnel.state {
                StateRow(health: .critical, text: why)
            }
            DisclosureGroup("Настройка Surge") {
                let snippet = SurgeSnippet.text(port: chain.localSocksPort, ingressHost: config.ingress?.server.host ?? "<IP ingress>")
                Text(snippet)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                HStack {
                    Button("Скопировать") { copyToClipboard(snippet) }
                    Text("Правила DIRECT для VPS Manager и ingress обязательны: иначе SSH туннеля уйдёт в сам туннель. UDP через SSH не проходит — выберите в Surge REJECT или DIRECT.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// One line per layer of the path, so a failure shows where it is: control plane, tunnel, ingress, links, egress,
    /// and the end-to-end probe. A running tunnel with a failed probe is not "working".
    private func layerRows(_ config: ChainConfig) -> [(name: String, health: Health, text: String)] {
        let status = services.chainStatus
        var rows: [(name: String, health: Health, text: String)] = []

        let failing = config.nodes.filter { status.nodes[$0.id]?.error != nil }
        let unchecked = config.nodes.contains { status.nodes[$0.id] == nil }
        if !failing.isEmpty {
            rows.append(("Управление", .critical, "нет связи с \(failing.map(\.server.name).joined(separator: ", "))"))
        } else if unchecked {
            rows.append(("Управление", .neutral, "проверяется…"))
        } else {
            rows.append(("Управление", .normal, "rulesd отвечает на всех узлах"))
        }

        switch services.tunnel.state {
        case .up(let ms): rows.append(("Туннель", .normal, "работает · \(ms) мс"))
        case .connecting: rows.append(("Туннель", .neutral, "подключается"))
        case .reconnecting(let why): rows.append(("Туннель", .warning, why))
        case .failed(let why): rows.append(("Туннель", .critical, why))
        case .stopped: rows.append(("Туннель", .neutral, "выключен"))
        }

        if let ingress = config.ingress, let node = status.nodes[ingress.id]?.status {
            if node.mihomo.active {
                rows.append((name: "Ingress", health: Health.normal, text: "mihomo запущен"))
            } else {
                rows.append((name: "Ingress", health: Health.critical, text: "mihomo не запущен"))
            }
            let alive = node.links.filter { $0.alive ?? ($0.unit == "active" && $0.listening) }.count
            let total = node.links.count
            if total == 0 {
                rows.append(("Связи", .warning, "ни одной связи не настроено"))
            } else {
                let health: Health = alive == total ? .normal : (alive == 0 ? .critical : .warning)
                rows.append(("Связи", health, "\(alive) из \(total) работают"))
            }
        }

        if let active = status.activeEgress {
            let primary = config.egress.first?.linkName
            if active.member == primary {
                rows.append((name: "Egress", health: Health.normal, text: "через \(active.member)"))
            } else {
                rows.append((name: "Egress", health: Health.warning, text: "резервный \(active.member)"))
            }
        }

        switch services.tunnel.traffic {
        case .unknown:
            let waiting = !trafficProbeEnabled
                ? "внешняя проверка выключена"
                : (services.tunnel.state.isUp ? "проверка через минуту" : "—")
            rows.append(("Трафик", .neutral, waiting))
        case let .ok(ip, latencyMS, _):
            let activeNode = status.activeEgress.flatMap { active in
                config.egress.first(where: { $0.linkName == active.member })
            }
            switch TrafficProbe.EgressCheck.evaluate(observed: ip, expected: activeNode?.expectedEgressIP) {
            case .unchecked:
                rows.append((name: "Трафик", health: Health.normal, text: "IP \(ip) · \(latencyMS) мс · ожидаемый IP не задан"))
            case .match:
                rows.append((name: "Трафик", health: Health.normal, text: "IP \(ip) · \(latencyMS) мс · совпадает с ожидаемым"))
            case .mismatch(let expected, let observed):
                let node = activeNode?.linkName ?? "egress"
                rows.append((name: "Трафик", health: Health.critical, text: "IP \(observed), ожидался \(expected) для \(node). Если правило отправило проверку напрямую, здесь адрес ingress."))
            }
        case .failed(.unreachable(let why)):
            rows.append((name: "Трафик", health: Health.warning, text: "внешняя проверка не прошла через цепочку: \(why)"))
        case .failed(.probeUnavailable(let why)):
            rows.append((name: "Трафик", health: Health.warning, text: "маршрут не проверен, проверочный адрес недоступен: \(why)"))
        }
        return rows
    }

    private func deployPanel(_ config: ChainConfig) -> some View {
        SectionCard(title: "Серверная часть", systemImage: "shippingbox") {
            HStack {
                if let manifest = try? services.components.bundledManifest() {
                    Text("В приложении: rulesd \(manifest.rulesd) · mihomo скачивается при установке")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    StateRow(health: .critical, text: ComponentError.rulesdNotBundled.localizedDescription)
                }
                Spacer()
                Button(services.deployer.isRunning ? "Идёт установка…" : "Установить / обновить") { deploy() }
                    .disabled(services.deployer.isRunning)
            }
            if let failure = services.deployer.lastError {
                StateRow(health: .critical, text: failure)
            }
            if !services.deployer.isRunning, let operation = services.deployer.operation, let text = RecoveryPlan.text(for: operation) {
                StateRow(health: operation.status == .failed ? .critical : .warning, text: text)
            }
            if !services.deployer.isRunning, !services.deployer.pendingCleanup.isEmpty {
                let names = services.deployer.pendingCleanup.map(\.serverName).joined(separator: ", ")
                HStack(alignment: .firstTextBaseline) {
                    StateRow(health: .warning, text: "Ключ связи не отозван: \(names). Повторим при следующей установке. Если сервера больше нет, запись можно убрать.")
                    Spacer()
                    Button("Убрать запись") { services.deployer.forgetPendingCleanup() }
                        .help("Серверы не меняются: приложение перестанет пытаться отозвать ключ")
                }
            }
            if !services.deployer.log.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(services.deployer.log) { line in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            journalIcon(line.status)
                            Text(line.serverName).font(.caption.weight(.semibold)).frame(width: 120, alignment: .leading)
                            Text(line.step).font(.caption)
                            if let detail = line.detail {
                                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func journalIcon(_ status: DeployLogLine.Status) -> some View {
        switch status {
        case .running: ProgressView().controlSize(.mini).frame(width: 14)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).frame(width: 14)
        case .skipped: Image(systemName: "arrow.uturn.right.circle").foregroundStyle(.secondary).frame(width: 14)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red).frame(width: 14)
        case .unknown: Image(systemName: "questionmark.circle").foregroundStyle(.orange).frame(width: 14)
        }
    }

    private func rulesPanel(_ config: ChainConfig) -> some View {
        SectionCard(title: "Правила", systemImage: "arrow.triangle.branch") {
            Picker("Узел", selection: $editRole) {
                Text("Ingress").tag(ChainRole.ingress)
                Text("Egress").tag(ChainRole.egress)
            }
            .pickerStyle(.segmented)
            .frame(width: 260)
            if editRole == .egress, config.egress.count > 1 {
                Picker("Egress", selection: $editEgressIndex) {
                    ForEach(Array(config.egress.enumerated()), id: \.offset) { index, node in
                        Text(node.server.name).tag(index)
                    }
                }
                .frame(width: 260)
            }
            if let node = editRole == .ingress ? config.ingress : config.egress[safe: editEgressIndex] ?? config.egress.first {
                RulesEditorView(server: node.server, role: node.role)
                    .id(node.id)
            }
        }
    }

    // MARK: Actions

    private func proxyFailed(_ message: String) {
        showWizard = false
        // An alert raised while the sheet is closing may be dropped.
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            error = message
        }
    }

    private func deploy() {
        guard let config = services.currentChain() else { return }
        let plan: ProxySecretStore.DeployPlan
        switch services.proxySecrets.deployPlan(for: config.id) {
        case .success(let value): plan = value
        case .failure(let unavailable):
            error = unavailable.localizedDescription
            return
        }
        Task {
            guard let outcome = await services.deployer.deploy(
                config, proxyURL: plan.proxyURL, removeProxy: plan.removeProxy, knownServers: servers.map(\.config)
            ) else { return }
            // An outcome means every egress node confirmed the removal; on any failure the intent stays.
            if plan.removeProxy { services.proxySecrets.finishRemoval(for: config.id) }
            for node in nodes where node.chainID == config.id {
                if let release = outcome.releases[node.id] {
                    node.installedRelease = release
                    node.lastDeployAt = .now
                }
                if let link = outcome.linkNames[node.id] { node.linkName = link }
            }
            try? context.save()
            services.chainDidChange()
            services.chainStatus.refreshNow()
            if !services.tunnel.state.isRunning, chain?.tunnelAutoStart == true {
                services.startTunnel(config)
            }
        }
    }

    private func uninstall(_ config: ChainConfig) {
        services.tunnel.stop()
        let client = RulesdClient(pool: services.pool)
        let pool = services.pool
        let components = services.components
        Task {
            var failures: [String] = []
            for node in config.nodes {
                do {
                    _ = try await client.uninstallIfPresent(purge: true, on: node.server) {
                        let uname = try await pool.run("uname -m", on: node.server, timeout: 20)
                        guard let arch = ServerArch(uname: uname.stdout) else {
                            throw ComponentError.unsupportedArch(uname.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
                        }
                        return try components.rulesd(for: arch).data
                    }
                } catch {
                    failures.append("\(node.server.name): \(describe(error))")
                }
            }
            if !failures.isEmpty { self.error = failures.joined(separator: "\n") }
            services.chainStatus.refreshNow()
        }
    }

    private func forget(_ chain: Chain) {
        services.tunnel.stop()
        for node in nodes where node.chainID == chain.id { context.delete(node) }
        do {
            try services.proxySecrets.remove(for: chain.id)
        } catch {
            self.error = "Цепочка удалена, но прокси остался в связке ключей: \(describe(error))"
        }
        services.proxySecrets.finishRemoval(for: chain.id)
        context.delete(chain)
        try? context.save()
        services.chainDidChange()
    }
}

/// Mac → ingress → egress cards with live state from `rulesd status`.
struct ChainDiagram: View {
    @Environment(AppServices.self) private var services
    let config: ChainConfig

    var body: some View {
        // Side by side when there is room, top to bottom in a narrow window.
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 10) { stages(arrow: "arrow.right") }
            VStack(alignment: .center, spacing: 8) { stages(arrow: "arrow.down") }
        }
    }

    @ViewBuilder
    private func stages(arrow: String) -> some View {
        card(title: "Mac", subtitle: "Surge → 127.0.0.1:\(config.localSocksPort)", health: tunnelHealth, detail: services.tunnel.state.title)
        Image(systemName: arrow).foregroundStyle(.secondary)
        if let ingress = config.ingress {
            card(title: ingress.server.name, subtitle: "ingress · \(ingress.server.host)", health: nodeHealth(ingress), detail: nodeDetail(ingress))
        }
        Image(systemName: arrow).foregroundStyle(.secondary)
        VStack(spacing: 8) {
            ForEach(config.egress) { node in
                card(
                    title: node.server.name,
                    subtitle: "egress · \(node.linkName ?? "—")" + (isActive(node) ? " · активен" : ""),
                    health: linkHealth(node),
                    detail: linkDetail(node)
                )
            }
        }
    }

    private func card(title: String, subtitle: String, health: Health, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle().fill(health.color).frame(width: 8, height: 8)
                Text(title).font(.headline).lineLimit(1)
            }
            Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Text(detail ?? " ").font(.caption2).foregroundStyle(.secondary).lineLimit(2)
        }
        // The ideal width keeps a long error text from forcing the vertical layout.
        .frame(minWidth: 180, idealWidth: 200, maxWidth: .infinity, alignment: .leading)
        .panel(tint: health == .critical ? health.color : nil, padding: 12)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), \(subtitle), \(detail ?? "нет данных")")
    }

    private var tunnelHealth: Health {
        switch services.tunnel.state {
        case .up: .normal
        case .connecting, .reconnecting: .warning
        case .failed: .critical
        case .stopped: .neutral
        }
    }

    private func state(_ node: ChainConfig.Node) -> ChainStatusService.NodeState? { services.chainStatus.nodes[node.id] }

    private func nodeHealth(_ node: ChainConfig.Node) -> Health {
        guard let state = state(node) else { return .neutral }
        if state.error != nil || state.status?.recoveryRequired == true { return .critical }
        return state.status?.mihomo.active == true ? .normal : .critical
    }

    private func nodeDetail(_ node: ChainConfig.Node) -> String? {
        guard let state = state(node) else { return "нет данных" }
        return ChainPresentation.nodeDetail(error: state.error, status: state.status, diff: state.diff)
    }

    private func link(_ node: ChainConfig.Node) -> NodeStatus.Link? {
        guard let ingress = config.ingress, let name = node.linkName else { return nil }
        return services.chainStatus.nodes[ingress.id]?.status?.links.first { $0.name == name }
    }

    private func isActive(_ node: ChainConfig.Node) -> Bool {
        services.chainStatus.activeEgress?.member == node.linkName
    }

    private func linkHealth(_ node: ChainConfig.Node) -> Health {
        if state(node)?.error != nil || state(node)?.status?.recoveryRequired == true { return .critical }
        guard let link = link(node) else { return .neutral }
        if link.unit != "active" || link.alive == false { return .critical }
        return link.alive == true ? .normal : .warning
    }

    private func linkDetail(_ node: ChainConfig.Node) -> String? {
        if let error = state(node)?.error { return error }
        if state(node)?.status?.recoveryRequired == true { return "нужно ручное восстановление" }
        guard let link = link(node) else { return "связь не настроена" }
        if link.unit != "active" { return "связь: \(link.unit)" }
        if link.alive == false { return "egress не отвечает" }
        return link.delayMS > 0 ? "задержка \(link.delayMS) мс" : "связь работает"
    }
}

/// Text the chain screen shows for pending, unknown, degraded and recovery. Kept free of views so tests can lock it.
enum ChainPresentation {
    static func withPending(_ message: String, pending: Int) -> String {
        pending > 0 ? "\(message) · не применено: \(pending)" : message
    }

    static func bannerLabel(title: String, message: String?) -> String {
        guard let message, !message.isEmpty else { return title }
        return "\(title). \(message)"
    }

    static func nodeDetail(error: String?, status: NodeStatus?, diff: RulesDiff?) -> String? {
        if let error { return error }
        guard let status else { return nil }
        var parts: [String] = []
        if status.recoveryRequired == true { parts.append("нужно ручное восстановление") }
        if status.installPending == true { parts.append("прерванное обновление") }
        if status.recoveryPending == true { parts.append("незакрытая операция") }
        if status.recoveryJournalError?.isEmpty == false { parts.append("журнал операций не читается") }
        parts.append(status.mihomo.active ? "mihomo работает" : "mihomo остановлен")
        if diff?.pending == true { parts.append("есть неприменённые правки") }
        if diff?.secretChanged == true { parts.append("секрет изменён — примените") }
        if status.runtimeState == .degraded { parts.append("деградация") }
        return parts.joined(separator: " · ")
    }
}

enum SurgeSnippet {
    static func text(port: Int, ingressHost: String) -> String {
        let hostRule = isIPv4(ingressHost) ? "IP-CIDR,\(ingressHost)/32,DIRECT,no-resolve" : "DOMAIN,\(ingressHost),DIRECT"
        return """
        [Proxy]
        Chain = socks5, 127.0.0.1, \(port)

        [Rule]
        # обязательно первыми: SSH самого VPS Manager до серверов не должен уходить в туннель
        PROCESS-NAME,VPSManager,DIRECT
        \(hostRule)
        # … ваши правила …
        FINAL,Chain
        """
    }

    private static func isIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { Int($0).map { (0...255).contains($0) } ?? false }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
