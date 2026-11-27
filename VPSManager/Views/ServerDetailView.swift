import SwiftData
import SwiftUI

enum ServerTab: String, CaseIterable, Identifiable {
    case overview = "Обзор"
    case terminal = "Терминал"
    case commands = "Команды"
    case docker = "Docker"
    case logs = "Логи"
    case settings = "Настройки"

    var id: String { rawValue }
}

struct ServerDetailView: View {
    let server: Server
    @State private var tab: ServerTab = .overview

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Group {
                switch tab {
                case .overview:
                    PlaceholderTab(title: "Мониторинг", systemImage: "chart.xyaxis.line")
                case .terminal:
                    TerminalTabsView(server: server)
                case .commands:
                    PlaceholderTab(title: "Команды", systemImage: "terminal")
                case .docker:
                    PlaceholderTab(title: "Docker и systemd", systemImage: "shippingbox")
                case .logs:
                    LogsView(server: server)
                case .settings:
                    ServerSettingsView(server: server)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle(server.name)
        .navigationSubtitle(server.config.address)
        // Fresh state when switching servers.
        .id(server.id)
    }

    private var header: some View {
        Picker("Раздел", selection: $tab) {
            ForEach(ServerTab.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(10)
    }
}

struct PlaceholderTab: View {
    let title: String
    let systemImage: String

    var body: some View {
        ContentUnavailableView(title, systemImage: systemImage, description: Text("Скоро"))
    }
}
