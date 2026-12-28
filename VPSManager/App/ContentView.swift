import SwiftData
import SwiftUI

enum SidebarItem: Hashable {
    case chain
    case server(UUID)
    case keys
    case commands
    case alerts
}

struct ContentView: View {
    @Environment(AppServices.self) private var services
    @Query(sort: \Server.name) private var servers: [Server]
    @State private var selection: SidebarItem?
    @State private var showAddServer = false
    @State private var didPickInitialSelection = false

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            // The background must not take part in layout: a ZStack with a full-bleed color changes the column's size.
            detail
                .frame(minWidth: Theme.detailMinWidth, maxWidth: .infinity, maxHeight: .infinity)
                .background { Theme.windowBackground.ignoresSafeArea() }
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: Theme.windowMinWidth, minHeight: Theme.windowMinHeight)
        .preferredColorScheme(.dark)
        .onChange(of: servers.map(\.config), initial: true) { _, configs in
            services.monitoring.sync(with: configs)
            services.alerts.sync(with: configs)
            if case .server(let id) = selection, !configs.contains(where: { $0.id == id }) { selection = nil }
        }
        .onAppear {
            guard !didPickInitialSelection else { return }
            didPickInitialSelection = true
            if selection == nil, let first = servers.first { selection = .server(first.id) }
        }
        .sheet(isPresented: $showAddServer) {
            AddServerWizard { selection = .server($0.id) }
        }
        .sheet(
            item: Binding(
                get: { services.hostKeyPrompts.current },
                set: { _ in }
            )
        ) { pending in
            HostKeyPromptSheet(challenge: pending.challenge) { services.hostKeyPrompts.resolve($0) }
        }
    }

    /// A native `List`: the system owns its layout (title bar inset, scrolling, resizing, keyboard navigation).
    /// The brand header is a safe-area inset, so it can never push the rows out of the column.
    private var sidebar: some View {
        List(selection: $selection) {
            Section("Основное") {
                SidebarRow(
                    title: "Цепочка",
                    subtitle: services.tunnel.state.title,
                    systemImage: "point.3.connected.trianglepath.dotted",
                    status: chainHealth,
                    statusText: chainStatusText
                )
                .tag(SidebarItem.chain)
            }

            Section {
                if servers.isEmpty {
                    Text("Добавьте первый сервер")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .selectionDisabled()
                }
                ForEach(servers) { server in
                    SidebarRow(
                        title: server.name,
                        subtitle: server.config.address,
                        systemImage: "server.rack",
                        status: server.monitoringEnabled ? services.monitoring.state(for: server.id).status.health : .neutral,
                        statusText: server.monitoringEnabled
                            ? services.monitoring.state(for: server.id).status.summary : "Мониторинг выключен"
                    )
                    .tag(SidebarItem.server(server.id))
                }
            } header: {
                HStack {
                    Text("Серверы")
                    Spacer()
                    Button { showAddServer = true } label: {
                        Image(systemName: "plus")
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Добавить сервер")
                    .accessibilityLabel("Добавить сервер")
                }
            }

            Section("Инструменты") {
                SidebarRow(title: "SSH-ключи", systemImage: "key.horizontal").tag(SidebarItem.keys)
                SidebarRow(title: "Команды", systemImage: "terminal").tag(SidebarItem.commands)
                SidebarRow(title: "Оповещения", systemImage: "bell.badge").tag(SidebarItem.alerts)
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .safeAreaInset(edge: .top, spacing: 0) { sidebarHeader }
        .background { Theme.sidebarBackground.ignoresSafeArea() }
        .navigationSplitViewColumnWidth(min: 220, ideal: 252, max: 290)
    }

    private var sidebarHeader: some View {
        HStack(spacing: 10) {
            Image(systemName: "server.rack")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("VPS MANAGER")
                    .font(.caption.weight(.bold))
                    .tracking(1.1)
                Text("Управление серверами")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.sidebarBackground)
    }

    @ViewBuilder
    private var detail: some View {
        switch selection {
        case .chain:
            ChainView()
        case .server(let id):
            if let server = servers.first(where: { $0.id == id }) {
                ServerDetailView(server: server)
            } else {
                ContentUnavailableView("Сервер не найден", systemImage: "questionmark.folder")
            }
        case .keys:
            KeysView()
        case .commands:
            CommandsView()
        case .alerts:
            AlertsView()
        case nil:
            ContentUnavailableView {
                Label(servers.isEmpty ? "Серверов пока нет" : "Выберите раздел", systemImage: "server.rack")
            } description: {
                Text(servers.isEmpty
                    ? "Добавьте первый сервер, чтобы видеть его нагрузку, открывать терминал и собирать цепочку."
                    : "Выберите сервер или инструмент в боковом меню.")
            } actions: {
                if servers.isEmpty {
                    Button("Добавить сервер…") { showAddServer = true }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private var chainHealth: Health {
        switch services.chainHealth {
        case .ok: .normal
        case .degraded: .warning
        case .down: .critical
        case .unknown, .off: .neutral
        }
    }

    private var chainStatusText: String {
        switch services.chainHealth {
        case .ok: "Цепочка работает"
        case .degraded(let why): "Работает с оговорками: \(why)"
        case .down(let why): "Не работает: \(why)"
        case .off: "Туннель выключен"
        case .unknown: "Нет данных"
        }
    }
}

/// One sidebar entry. Selection highlight and hit area come from the `List`.
private struct SidebarRow: View {
    let title: String
    var subtitle: String?
    let systemImage: String
    var status: Health?
    /// The state in words: a colored dot alone says nothing to VoiceOver or a color-blind user.
    var statusText: String?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout)
                    .lineLimit(1)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if let status {
                Circle()
                    .fill(status.color)
                    .frame(width: 7, height: 7)
                    .accessibilityLabel(statusText ?? "")
            }
        }
        .padding(.vertical, 3)
        .help(statusText ?? "")
    }
}
