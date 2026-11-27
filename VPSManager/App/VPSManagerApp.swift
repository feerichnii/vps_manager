import SwiftData
import SwiftUI

@main
struct VPSManagerApp: App {
    private let container: ModelContainer
    @State private var services: AppServices

    init() {
        let schema = Schema([Server.self, SSHKeyRecord.self, CommandSnippet.self, AlertRule.self])
        do {
            let container = try ModelContainer(for: schema)
            self.container = container
            _services = State(initialValue: AppServices(container: container))
        } catch {
            fatalError("Не удалось открыть хранилище SwiftData: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup("VPS Manager", id: "main") {
            ContentView()
                .environment(services)
        }
        .modelContainer(container)
        .defaultSize(width: 1200, height: 780)

        MenuBarExtra {
            MenuBarContent()
                .environment(services)
                .modelContainer(container)
        } label: {
            MenuBarLabel()
                .environment(services)
                .modelContainer(container)
        }
    }
}
