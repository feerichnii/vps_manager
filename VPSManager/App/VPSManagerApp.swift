import SwiftData
import SwiftUI

@main
struct VPSManagerApp: App {
    let container: ModelContainer

    init() {
        let schema = Schema([Server.self, SSHKeyRecord.self, CommandSnippet.self, AlertRule.self])
        do {
            container = try ModelContainer(for: schema)
        } catch {
            fatalError("Не удалось открыть хранилище SwiftData: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup("VPS Manager") {
            ContentView()
        }
        .modelContainer(container)
        .defaultSize(width: 1200, height: 780)
    }
}
