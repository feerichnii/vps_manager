import SwiftUI

/// "Docker" tab: containers and failed systemd units with start/stop/restart/logs actions.
struct DockerView: View {
    @Environment(AppServices.self) private var services
    let server: Server

    @State private var busy: Set<String> = []
    @State private var errorMessage: String?
    @State private var logTarget: LogTarget?
    @State private var confirmStop: PendingStop?

    private struct LogTarget: Identifiable {
        enum Kind { case container, unit }
        let kind: Kind
        let id: String
        let title: String
    }

    private struct PendingStop: Identifiable {
        let id: String
        let title: String
        let isContainer: Bool
    }

    var body: some View {
        let state = services.monitoring.state(for: server.id)
        Group {
            if !server.monitoringEnabled {
                ContentUnavailableView {
                    Label("Мониторинг выключен", systemImage: "shippingbox")
                } description: {
                    Text("Список контейнеров и служб собирается вместе с метриками.")
                } actions: {
                    Button("Включить мониторинг") { server.monitoringEnabled = true }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                content(state)
            }
        }
        .errorAlert(message: $errorMessage)
        .sheet(item: $logTarget) { target in
            ServiceLogSheet(title: target.title) { try await loadLogs(target) }
        }
        .confirmationDialog(
            "Остановить «\(confirmStop?.title ?? "")»?",
            isPresented: Binding(get: { confirmStop != nil }, set: { if !$0 { confirmStop = nil } }),
            presenting: confirmStop
        ) { pending in
            Button("Остановить", role: .destructive) {
                if pending.isContainer {
                    runContainer(.stop, id: pending.id)
                } else {
                    runUnit(.stop, name: pending.id)
                }
            }
        }
    }

    // MARK: Content

    private func content(_ state: ServerMonitorState) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.spacing) {
                header(state)

                if state.status.isOffline {
                    NoticeBanner(
                        health: .warning,
                        title: "Сервер недоступен",
                        message: "Показаны последние известные данные. Действия станут доступны после восстановления связи.",
                        systemImage: "wifi.slash"
                    )
                }

                dockerSections(state)
                systemdSection(state)
            }
            .padding(20)
        }
    }

    private func header(_ state: ServerMonitorState) -> some View {
        HStack {
            Text(state.lastUpdate.map { "Обновлено в \($0.formatted(date: .omitted, time: .standard))" } ?? "Нет данных")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                services.monitoring.refreshNow(server.id)
            } label: {
                Label("Обновить", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    // MARK: Docker

    @ViewBuilder
    private func dockerSections(_ state: ServerMonitorState) -> some View {
        switch state.dockerAvailability {
        case .unknown:
            SectionCard(title: "Контейнеры Docker", systemImage: "shippingbox") {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Данные собираются…").foregroundStyle(.secondary)
                }
            }
        case .notInstalled:
            SectionCard(title: "Контейнеры Docker", systemImage: "shippingbox") {
                PanelEmptyState(
                    title: "Docker не установлен",
                    message: "На этом сервере не найдена команда docker. Установите Docker, и контейнеры появятся здесь.",
                    systemImage: "shippingbox"
                )
            }
        case .unavailable(let message):
            SectionCard(title: "Контейнеры Docker", systemImage: "shippingbox", tint: .orange) {
                PanelEmptyState(
                    title: "Docker недоступен",
                    message: "\(message)\nПроверьте, что демон запущен и пользователь входит в группу docker.",
                    systemImage: "exclamationmark.triangle.fill",
                    health: .warning
                )
            }
        case .available:
            summaryCards(state.containers)
            let problems = DockerPresentation.problems(in: state.containers)
            if !problems.isEmpty { problemsBlock(problems) }
            SectionCard(title: "Контейнеры", systemImage: "shippingbox") {
                containerList(state.containers)
            }
        }
    }

    private func summaryCards(_ containers: [DockerContainer]) -> some View {
        let summary = DockerPresentation.summary(of: containers)
        let failed = DockerPresentation.problems(in: containers).filter(\.display.isFailed).count
        return LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 220), spacing: Theme.gridSpacing)],
            spacing: Theme.gridSpacing
        ) {
            MetricCard(
                title: "Работают",
                systemImage: "play.circle.fill",
                value: "\(summary.running)",
                detail: "из \(summary.total) \(Format.plural(summary.total, "контейнера", "контейнеров", "контейнеров"))",
                iconTint: summary.running > 0 ? .green : .secondary
            )
            MetricCard(
                title: "Остановлены",
                systemImage: "stop.circle.fill",
                value: "\(summary.stopped)",
                detail: failed > 0 ? "с ошибкой: \(failed)" : "штатно",
                health: failed > 0 ? .critical : .neutral,
                iconTint: .secondary
            )
            MetricCard(
                title: "Перезапускаются",
                systemImage: "arrow.triangle.2.circlepath.circle.fill",
                value: "\(summary.restarting)",
                detail: summary.restarting > 0 ? "нужно проверить" : "нет",
                health: summary.restarting > 0 ? .warning : .neutral,
                iconTint: .secondary
            )
        }
    }

    private func problemsBlock(_ problems: [(container: DockerContainer, display: DockerDisplay)]) -> some View {
        let hasFailed = problems.contains { $0.display.isFailed }
        return SectionCard(
            title: "Требуют внимания",
            systemImage: "exclamationmark.triangle.fill",
            tint: hasFailed ? .red : .orange
        ) {
            ForEach(problems, id: \.container.id) { item in
                HStack(spacing: 12) {
                    Image(systemName: item.display.health.symbol)
                        .foregroundStyle(item.display.health.color)
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.container.name).font(.callout.weight(.semibold))
                        Text(item.display.problemText ?? "")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 12)
                    ToneButton(title: "Логи", systemImage: "doc.text") {
                        logTarget = LogTarget(kind: .container, id: item.container.id, title: "Логи: \(item.container.name)")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func containerList(_ containers: [DockerContainer]) -> some View {
        if containers.isEmpty {
            PanelEmptyState(
                title: "Контейнеров нет",
                message: "Запустите первый контейнер командой docker run или docker compose up -d, и он появится в списке.",
                systemImage: "shippingbox"
            )
        } else {
            ForEach(containers) { container in
                ContainerRow(container: container, busy: busy.contains(container.id)) { action in
                    if action == .stop {
                        confirmStop = PendingStop(id: container.id, title: container.name, isContainer: true)
                    } else {
                        runContainer(action, id: container.id)
                    }
                } showLogs: {
                    logTarget = LogTarget(kind: .container, id: container.id, title: "Логи: \(container.name)")
                }
                if container.id != containers.last?.id { Divider() }
            }
        }
    }

    // MARK: systemd

    private func systemdSection(_ state: ServerMonitorState) -> some View {
        let failed = state.failedUnits
        let hasFailed = !(failed?.isEmpty ?? true)
        return SectionCard(
            title: "Службы systemd",
            systemImage: hasFailed ? "xmark.octagon.fill" : "gearshape.2",
            tint: hasFailed ? .red : nil
        ) {
            if let failed {
                if failed.isEmpty {
                    StateRow(health: .normal, text: "Упавших служб нет")
                } else {
                    Text("Упавших служб: \(failed.count)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    ForEach(failed) { unit in
                        UnitRow(unit: unit, busy: busy.contains(unit.name)) {
                            runUnit(.restart, name: unit.name)
                        } reset: {
                            resetUnit(unit.name)
                        } showLogs: {
                            logTarget = LogTarget(kind: .unit, id: unit.name, title: "journalctl: \(unit.name)")
                        }
                        if unit.id != failed.last?.id { Divider() }
                    }
                    Label("Для действий нужен root или sudo без пароля.", systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Данные собираются…").foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: Actions

    private func runContainer(_ action: ServiceAction, id: String) {
        if action != .start, let name = services.monitoring.state(for: server.id).containers.first(where: { $0.id == id })?.name {
            // A deliberate stop/restart must not trigger a "container went down" alert.
            services.alerts.acknowledgeContainerStop(serverID: server.id, name: name)
        }
        perform(id) { control, config in try await control.containerAction(action, id: id, on: config) }
    }

    private func runUnit(_ action: ServiceAction, name: String) {
        perform(name) { control, config in try await control.unitAction(action, unit: name, on: config) }
    }

    private func resetUnit(_ name: String) {
        perform(name) { control, config in try await control.resetFailed(unit: name, on: config) }
    }

    private func perform(_ key: String, _ work: @escaping @Sendable (ServiceControl, ServerConfig) async throws -> Void) {
        let control = services.serviceControl
        let config = server.config
        busy.insert(key)
        Task {
            do {
                try await work(control, config)
            } catch {
                errorMessage = describe(error)
            }
            busy.remove(key)
            services.monitoring.refreshNow(config.id)
        }
    }

    private func loadLogs(_ target: LogTarget) async throws -> String {
        let control = services.serviceControl
        let config = server.config
        switch target.kind {
        case .container: return try await control.containerLogs(id: target.id, on: config)
        case .unit: return try await control.unitLogs(unit: target.id, on: config)
        }
    }
}

// MARK: - Rows

private struct ContainerRow: View {
    let container: DockerContainer
    let busy: Bool
    let act: (ServiceAction) -> Void
    let showLogs: () -> Void

    var body: some View {
        let display = DockerPresentation.display(for: container)
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: icon(display))
                .font(.title3)
                .foregroundStyle(display.health.color)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(container.name)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    StatusPill(text: display.stateTitle, health: display.health)
                    if let check = display.healthCheck {
                        StatusPill(text: check.title, health: check.health)
                    }
                }
                Text(container.image)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(display.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            HStack(spacing: 8) {
                if busy { ProgressView().controlSize(.small) }
                if container.isRunning || container.state == "restarting" {
                    ToneButton(title: "Стоп", systemImage: "stop.fill", tone: .stop) { act(.stop) }
                    ToneButton(title: "Перезапуск", systemImage: "arrow.clockwise") { act(.restart) }
                } else {
                    ToneButton(title: "Запустить", systemImage: "play.fill", tone: .start) { act(.start) }
                }
                ToneButton(title: "Логи", systemImage: "doc.text", action: showLogs)
            }
        }
        .padding(.vertical, 4)
        .disabled(busy)
    }

    private func icon(_ display: DockerDisplay) -> String {
        switch container.state {
        case "running": "play.circle.fill"
        case "restarting": "arrow.triangle.2.circlepath.circle.fill"
        case "paused": "pause.circle.fill"
        case "dead": "xmark.octagon.fill"
        default: display.isFailed ? "xmark.circle.fill" : "stop.circle.fill"
        }
    }
}

private struct UnitRow: View {
    let unit: FailedUnit
    let busy: Bool
    let restart: () -> Void
    let reset: () -> Void
    let showLogs: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "xmark.octagon.fill")
                .foregroundStyle(Health.critical.color)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(unit.name).font(.callout.weight(.semibold)).lineLimit(1)
                if !unit.description.isEmpty {
                    Text(unit.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 12)
            HStack(spacing: 8) {
                if busy { ProgressView().controlSize(.small) }
                ToneButton(title: "Перезапустить", systemImage: "arrow.clockwise", action: restart)
                ToneButton(title: "Сбросить", systemImage: "arrow.uturn.backward", action: reset)
                    .help("systemctl reset-failed")
                ToneButton(title: "Логи", systemImage: "doc.text", action: showLogs)
            }
        }
        .padding(.vertical, 4)
        .disabled(busy)
    }
}

struct ServiceLogSheet: View {
    let title: String
    let load: () async throws -> String

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var isLoading = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                if isLoading { ProgressView().controlSize(.small) }
                Button("Обновить") { reload() }
                Button("Копировать") { copyToClipboard(text) }.disabled(text.isEmpty)
                Button("Закрыть") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(12)
            Divider()
            if let error {
                Text(error).foregroundStyle(.red).padding().frame(maxWidth: .infinity, alignment: .leading)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    Text(text.isEmpty && !isLoading ? "(пусто)" : text)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                    Color.clear.frame(height: 1).id("bottom")
                }
                .onChange(of: text) { proxy.scrollTo("bottom") }
            }
        }
        .frame(minWidth: 720, minHeight: 460)
        .task { reload() }
    }

    private func reload() {
        guard !isLoading else { return }
        isLoading = true
        error = nil
        Task {
            do {
                text = try await load()
            } catch {
                self.error = describe(error)
            }
            isLoading = false
        }
    }
}
