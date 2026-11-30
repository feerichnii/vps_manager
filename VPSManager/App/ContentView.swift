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

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            ZStack {
                Theme.windowBackground.ignoresSafeArea()
                detail
            }
        }
        .navigationSplitViewStyle(.balanced)
        .preferredColorScheme(.dark)
        .onChange(of: servers.map(\.config), initial: true) { _, configs in
            services.monitoring.sync(with: configs)
            services.alerts.sync(with: configs)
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

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "server.rack")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("VPS MANAGER")
                        .font(.caption.weight(.bold))
                        .tracking(1.1)
                    Text("Infrastructure control")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.45))
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 20)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 5) {
                        SidebarSectionHeader(title: "Основное")
                        SidebarNavigationRow(
                            title: "Цепочка",
                            subtitle: services.tunnel.state.title,
                            systemImage: "point.3.connected.trianglepath.dotted",
                            selected: selection == .chain,
                            status: chainHealth
                        ) { selection = .chain }
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        SidebarSectionHeader(title: "Серверы") {
                            showAddServer = true
                        }
                        if servers.isEmpty {
                            Text("Добавьте первый сервер")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.42))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                        } else {
                            ForEach(servers) { server in
                                let state = services.monitoring.state(for: server.id)
                                SidebarNavigationRow(
                                    title: server.name,
                                    subtitle: server.config.address,
                                    systemImage: "server.rack",
                                    selected: selection == .server(server.id),
                                    status: server.monitoringEnabled ? state.status.health : .neutral
                                ) { selection = .server(server.id) }
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        SidebarSectionHeader(title: "Инструменты")
                        SidebarNavigationRow(
                            title: "SSH-ключи",
                            systemImage: "key.horizontal",
                            selected: selection == .keys
                        ) { selection = .keys }
                        SidebarNavigationRow(
                            title: "Команды",
                            systemImage: "terminal",
                            selected: selection == .commands
                        ) { selection = .commands }
                        SidebarNavigationRow(
                            title: "Оповещения",
                            systemImage: "bell.badge",
                            selected: selection == .alerts
                        ) { selection = .alerts }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 20)
            }

            Spacer(minLength: 0)
            Divider().overlay(Color.white.opacity(0.08))
            HStack(spacing: 8) {
                Image(systemName: "shield.lefthalf.filled")
                    .foregroundStyle(Theme.accent)
                Text("Безопасное подключение")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.5))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(maxHeight: .infinity)
        .background(Theme.sidebarBackground)
        .navigationSplitViewColumnWidth(min: 220, ideal: 252, max: 290)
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
            ContentUnavailableView(
                "Выберите раздел",
                systemImage: "square.grid.2x2",
                description: Text("Выберите сервер или инструмент в боковом меню.")
            )
        }
    }

    private var chainHealth: Health {
        switch services.chainStatus.health {
        case .ok: .normal
        case .degraded: .warning
        case .down: .critical
        case .unknown: .neutral
        }
    }
}

private struct SidebarSectionHeader: View {
    let title: String
    var action: (() -> Void)?

    init(title: String, action: (() -> Void)? = nil) {
        self.title = title
        self.action = action
    }

    var body: some View {
        HStack {
            Text(title.uppercased())
                .font(.caption2.weight(.semibold))
                .tracking(0.8)
                .foregroundStyle(.white.opacity(0.42))
            Spacer()
            if let action {
                Button(action: action) {
                    Image(systemName: "plus")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 22, height: 22)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .help("Добавить сервер")
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 3)
    }
}

private struct SidebarNavigationRow: View {
    let title: String
    var subtitle: String?
    let systemImage: String
    let selected: Bool
    var status: Health?
    let action: () -> Void

    init(
        title: String,
        subtitle: String? = nil,
        systemImage: String,
        selected: Bool,
        status: Health? = nil,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.selected = selected
        self.status = status
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 20)
                    .foregroundStyle(selected ? Color.white : Color.white.opacity(0.62))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.callout.weight(selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.white : Color.white.opacity(0.88))
                        .lineLimit(1)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(selected ? Color.white.opacity(0.62) : Color.white.opacity(0.42))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if let status {
                    Circle()
                        .fill(status.color)
                        .frame(width: 7, height: 7)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, subtitle == nil ? 8 : 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Theme.sidebarSelection : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
