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
                    OverviewView(server: server)
                case .terminal:
                    TerminalTabsView(server: server)
                case .commands:
                    CommandsView(lockedServer: server)
                case .docker:
                    DockerView(server: server)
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
        .controlSize(.large)
        .frame(maxWidth: 720)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }
}

struct PlaceholderTab: View {
    let title: String
    let systemImage: String

    var body: some View {
        ContentUnavailableView(title, systemImage: systemImage, description: Text("Скоро"))
    }
}
