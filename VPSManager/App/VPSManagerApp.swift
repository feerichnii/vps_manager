import SwiftData
import SwiftUI

@main
struct VPSManagerApp: App {
    @State private var root = AppRoot()

    var body: some Scene {
        WindowGroup("VPS Manager", id: "main") {
            Group {
                if let failure = root.failure {
                    StorageRecoveryView(
                        reason: failure,
                        location: root.locations.directory,
                        retry: { root.retry() },
                        importBackup: { root.importBackup(from: $0) }
                    )
                    .preferredColorScheme(.dark)
                } else {
                    ContentView()
                }
            }
            .environment(root.services)
            .modelContainer(root.container)
        }
        .defaultSize(width: 1200, height: 780)
        .windowResizability(.contentMinSize)

        Settings {
            SettingsView()
                .preferredColorScheme(.dark)
        }

        // Chain client: on/off for the Surge tunnel and the chain at a glance.
        MenuBarExtra {
            ChainMenuPanel()
                .preferredColorScheme(.dark)
                .environment(root.services)
                .modelContainer(root.container)
        } label: {
            ChainMenuLabel()
                .environment(root.services)
        }
        .menuBarExtraStyle(.window)

        MenuBarExtra {
            MenuBarContent()
                .environment(root.services)
                .modelContainer(root.container)
        } label: {
            MenuBarLabel()
                .environment(root.services)
                .modelContainer(root.container)
        }
    }
}

/// Opens the store and builds the services. If the store cannot be opened, the app keeps running on an empty
/// in-memory container with inert services (nothing is written to disk, nothing starts) and the main window
/// offers recovery instead of crashing or creating an empty store over the user's data.
@MainActor
@Observable
final class AppRoot {
    private(set) var container: ModelContainer
    private(set) var services: AppServices
    private(set) var failure: String?
    let locations = StorageBootstrap.Locations.standard

    init() {
        // `--demo`: in-memory store with fake servers, so the UI can be reviewed without touching real data.
        // Unit tests run inside the app: they must not migrate or open the user's store either.
        let demo = DemoData.isEnabled
        if demo || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            let container = Self.memoryContainer()
            if demo { DemoData.seed(container.mainContext) }
            let services = AppServices(container: container, demo: demo)
            if demo { DemoData.populate(services.monitoring) }
            self.container = container
            self.services = services
            return
        }
        let locations = StorageBootstrap.Locations.standard
        let opened = Self.open(StorageBootstrap(locations: locations).prepare(), at: locations)
        container = opened.container
        services = opened.services
        failure = opened.failure
    }

    func retry() {
        apply(Self.open(StorageBootstrap(locations: locations).prepare(), at: locations))
    }

    func importBackup(from url: URL) {
        apply(Self.open(StorageBootstrap(locations: locations).importBackup(from: url), at: locations))
    }

    private struct Opened {
        var container: ModelContainer
        var services: AppServices
        var failure: String?
    }

    private func apply(_ opened: Opened) {
        container = opened.container
        services = opened.services
        failure = opened.failure
    }

    private static func open(_ outcome: StorageBootstrap.Outcome, at locations: StorageBootstrap.Locations) -> Opened {
        let reason: String
        if case .failed(let why) = outcome {
            reason = why
        } else {
            do {
                let schema = AppSchema.current
                let container = try ModelContainer(
                    for: schema, configurations: ModelConfiguration(schema: schema, url: locations.store)
                )
                return Opened(container: container, services: AppServices(container: container))
            } catch {
                reason = "Не удалось открыть хранилище \(locations.store.path): \(error.localizedDescription)"
            }
        }
        // Inert services on a throw-away container: the menus keep working, nothing touches the disk.
        let placeholder = memoryContainer()
        return Opened(container: placeholder, services: AppServices(container: placeholder, demo: true), failure: reason)
    }

    private static func memoryContainer() -> ModelContainer {
        let schema = AppSchema.current
        do {
            return try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
        } catch {
            fatalError("Не удалось создать хранилище в памяти: \(error)")
        }
    }
}
