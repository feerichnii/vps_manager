import AppKit
import SwiftData
import SwiftUI

/// Menu-bar icon: turns into a warning glyph when any monitored server is offline.
struct MenuBarLabel: View {
    @Environment(AppServices.self) private var services
    @Query private var servers: [Server]

    var body: some View {
        let anyOffline = servers.contains { $0.monitoringEnabled && services.monitoring.state(for: $0.id).status.isOffline }
        Image(systemName: anyOffline ? "exclamationmark.triangle.fill" : "server.rack")
    }
}

struct MenuBarContent: View {
    @Environment(AppServices.self) private var services
    @Environment(\.openWindow) private var openWindow
    @Query(sort: \Server.name) private var servers: [Server]

    var body: some View {
        if servers.isEmpty {
            Text("Серверов нет")
        }
        ForEach(servers) { server in
            let state = services.monitoring.state(for: server.id)
            Button {
                show()
            } label: {
                Label {
                    Text("\(server.name)\(summary(server, state))")
                } icon: {
                    Image(systemName: icon(server, state))
                }
            }
        }
        Divider()
        Button("Открыть VPS Manager") { show() }
        Button("Выйти") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func show() {
        if let window = NSApp.windows.first(where: { $0.canBecomeMain }) {
            window.makeKeyAndOrderFront(nil) // reuse the existing window (also un-minimizes via activate)
            if window.isMiniaturized { window.deminiaturize(nil) }
        } else {
            openWindow(id: "main")
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    private func icon(_ server: Server, _ state: ServerMonitorState) -> String {
        guard server.monitoringEnabled else { return "circle.dashed" }
        switch state.status {
        case .unknown: return "circle"
        case .online: return "checkmark.circle.fill"
        case .offline: return "xmark.circle.fill"
        }
    }

    private func summary(_ server: Server, _ state: ServerMonitorState) -> String {
        guard server.monitoringEnabled else { return " — мониторинг выключен" }
        switch state.status {
        case .unknown: return ""
        case .offline: return " — недоступен"
        case .online:
            guard let latest = state.latest else { return "" }
            return " — CPU \(Format.percent(latest.cpuPercent)) · RAM \(Format.percent(latest.memPercent))"
        }
    }
}
