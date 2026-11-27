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
                    Text("Список контейнеров и сервисов собирается вместе с метриками.")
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

    @ViewBuilder
    private func content(_ state: ServerMonitorState) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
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
                }

                if state.status.isOffline {
                    Label("Сервер недоступен — показаны последние известные данные", systemImage: "wifi.slash")
                        .foregroundStyle(.orange)
                }

                SectionCard(title: "Docker-контейнеры") {
                    containers(state)
                }
                SectionCard(title: "Упавшие сервисы systemd") {
                    units(state)
                }
            }
            .padding(16)
        }
    }

    @ViewBuilder
    private func containers(_ state: ServerMonitorState) -> some View {
        switch state.dockerAvailability {
        case .unknown:
            Text("Данные ещё не собраны").foregroundStyle(.secondary)
        case .notInstalled:
            Text("Docker не установлен на этом сервере").foregroundStyle(.secondary)
        case .unavailable(let message):
            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            Text("Проверьте, что пользователь входит в группу docker.")
                .font(.caption).foregroundStyle(.secondary)
        case .available:
            if state.containers.isEmpty {
                Text("Контейнеров нет").foregroundStyle(.secondary)
            }
            ForEach(state.containers) { container in
                ContainerRow(container: container, busy: busy.contains(container.id)) { action in
                    if action == .stop {
                        confirmStop = PendingStop(id: container.id, title: container.name, isContainer: true)
                    } else {
                        runContainer(action, id: container.id)
                    }
                } showLogs: {
                    logTarget = LogTarget(kind: .container, id: container.id, title: "Логи: \(container.name)")
                }
                if container.id != state.containers.last?.id { Divider() }
            }
        }
    }

    @ViewBuilder
    private func units(_ state: ServerMonitorState) -> some View {
        if let failed = state.failedUnits {
            if failed.isEmpty {
                Label("Упавших сервисов нет", systemImage: "checkmark.circle").foregroundStyle(.green)
            }
            ForEach(failed) { unit in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(unit.name).font(.callout.weight(.medium))
                        if !unit.description.isEmpty {
                            Text(unit.description).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if busy.contains(unit.name) { ProgressView().controlSize(.small) }
                    Button("Перезапустить") { runUnit(.restart, name: unit.name) }
                    Button("Сбросить") { resetUnit(unit.name) }
                        .help("systemctl reset-failed")
                    Button("Логи") {
                        logTarget = LogTarget(kind: .unit, id: unit.name, title: "journalctl: \(unit.name)")
                    }
                }
                .disabled(busy.contains(unit.name))
                if unit.id != failed.last?.id { Divider() }
            }
            Text("Для действий нужен root или sudo без пароля.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Text("Данные ещё не собраны").foregroundStyle(.secondary)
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

private struct ContainerRow: View {
    let container: DockerContainer
    let busy: Bool
    let act: (ServiceAction) -> Void
    let showLogs: () -> Void

    var body: some View {
        HStack {
            Circle().fill(color).frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 2) {
                Text(container.name).font(.callout.weight(.medium))
                Text("\(container.image) · \(container.status)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if busy { ProgressView().controlSize(.small) }
            if container.isRunning {
                Button("Стоп") { act(.stop) }
                Button("Рестарт") { act(.restart) }
            } else {
                Button("Запустить") { act(.start) }
            }
            Button("Логи", action: showLogs)
        }
        .disabled(busy)
    }

    private var color: Color {
        switch container.state {
        case "running": .green
        case "restarting", "paused": .orange
        case "exited", "dead": .red
        default: .gray
        }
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
