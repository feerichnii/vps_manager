import SwiftData
import SwiftUI

enum SidebarItem: Hashable {
    case server(UUID)
    case keys
    case commands
}

struct ContentView: View {
    @Environment(AppServices.self) private var services
    @Query(sort: \Server.name) private var servers: [Server]
    @State private var selection: SidebarItem?
    @State private var showAddServer = false

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section("Серверы") {
                    ForEach(servers) { server in
                        ServerRow(server: server)
                            .tag(SidebarItem.server(server.id))
                    }
                }
                Section("Инструменты") {
                    Label("SSH-ключи", systemImage: "key.horizontal")
                        .tag(SidebarItem.keys)
                    Label("Команды", systemImage: "terminal")
                        .tag(SidebarItem.commands)
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 240)
            .toolbar {
                ToolbarItem {
                    Button {
                        showAddServer = true
                    } label: {
                        Label("Добавить сервер", systemImage: "plus")
                    }
                }
            }
        } detail: {
            detail
        }
        .sheet(isPresented: $showAddServer) {
            Text("Мастер добавления сервера")
                .padding(40)
        }
        .sheet(
            item: Binding(
                get: { services.hostKeyPrompts.current },
                set: { _ in } // resolved only through the buttons
            )
        ) { pending in
            HostKeyPromptSheet(challenge: pending.challenge) { services.hostKeyPrompts.resolve($0) }
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch selection {
        case .server(let id):
            if let server = servers.first(where: { $0.id == id }) {
                ServerDetailView(server: server)
            } else {
                ContentUnavailableView("Сервер не найден", systemImage: "questionmark.folder")
            }
        case .keys:
            KeysView()
        case .commands:
            Text("Команды")
        case nil:
            ContentUnavailableView(
                "Выберите сервер",
                systemImage: "server.rack",
                description: Text("Добавьте VPS кнопкой «+» в сайдбаре.")
            )
        }
    }
}

struct ServerRow: View {
    let server: Server

    var body: some View {
        HStack {
            Image(systemName: "server.rack")
            VStack(alignment: .leading, spacing: 2) {
                Text(server.name)
                Text(server.config.address)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
