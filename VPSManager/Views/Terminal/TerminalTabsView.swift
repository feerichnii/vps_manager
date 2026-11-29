import AppKit
import SwiftTerm
import SwiftUI

/// Embeds a session's persistent SwiftTerm view.
struct TerminalHostView: NSViewRepresentable {
    let session: TerminalSession

    func makeNSView(context: Context) -> TerminalView {
        let view = session.terminalView
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        return view
    }

    func updateNSView(_ nsView: TerminalView, context: Context) {}
}

struct TerminalTabsView: View {
    @Environment(AppServices.self) private var services
    let server: Server

    @State private var sessionToClose: TerminalSession?

    var body: some View {
        let workspace = services.terminalWorkspace(for: server)
        VStack(spacing: 0) {
            tabBar(workspace)
            Divider()
            if let session = workspace.selected {
                TerminalHostView(session: session)
                    .id(session.id)
                    .overlay(alignment: .top) { statusBanner(session) }
            } else {
                ContentUnavailableView {
                    Label("Нет открытых терминалов", systemImage: "terminal")
                } actions: {
                    Button("Открыть терминал") { workspace.addSession() }
                }
            }
        }
        .onAppear {
            if workspace.sessions.isEmpty { workspace.addSession() }
        }
        .confirmationDialog(
            "Закрыть сессию?",
            isPresented: Binding(get: { sessionToClose != nil }, set: { if !$0 { sessionToClose = nil } }),
            titleVisibility: .visible
        ) {
            Button("Закрыть", role: .destructive) {
                if let session = sessionToClose { workspace.close(session) }
                sessionToClose = nil
            }
        } message: {
            Text("Запущенные в ней программы будут прерваны.")
        }
    }

    private func tabBar(_ workspace: TerminalWorkspace) -> some View {
        HStack(spacing: 4) {
            ForEach(workspace.sessions) { session in
                HStack(spacing: 6) {
                    Circle()
                        .fill(color(for: session.state))
                        .frame(width: 7, height: 7)
                    Text(session.title).lineLimit(1)
                    Button {
                        if session.isActive { sessionToClose = session } else { workspace.close(session) }
                    } label: {
                        Image(systemName: "xmark").font(.caption2)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    workspace.selectedID == session.id ? SwiftUI.Color.accentColor.opacity(0.25) : SwiftUI.Color.clear,
                    in: RoundedRectangle(cornerRadius: 6)
                )
                .contentShape(Rectangle())
                .onTapGesture { workspace.selectedID = session.id }
            }
            Button { workspace.addSession() } label: { Image(systemName: "plus") }
                .buttonStyle(.borderless)
                .help("Новый терминал")
            Spacer()
            if let session = workspace.selected, session.logURL != nil {
                Button {
                    session.setLoggingPaused(!session.isLoggingPaused)
                } label: {
                    Label(
                        session.isLoggingPaused ? "Возобновить лог" : "Пауза лога",
                        systemImage: session.isLoggingPaused ? "record.circle" : "pause.circle"
                    )
                }
                .buttonStyle(.borderless)
                .foregroundStyle(session.isLoggingPaused ? Health.warning.color : SwiftUI.Color.secondary)
                .help("Не записывать вывод терминала в лог, например при вводе пароля в программе")
            }
            if let url = workspace.selected?.logURL {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } label: {
                    Label("Лог сессии", systemImage: "doc.text.magnifyingglass")
                }
                .buttonStyle(.borderless)
                .help("Показать файл лога в Finder")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func statusBanner(_ session: TerminalSession) -> some View {
        if case .closed(let reason) = session.state {
            HStack {
                Image(systemName: "bolt.slash")
                Text("Сессия закрыта\(reason.map { ": \($0)" } ?? "")")
                Button("Переподключить") { session.restart() }
            }
            .padding(8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .padding(10)
        }
    }

    private func color(for state: TerminalSession.State) -> SwiftUI.Color {
        switch state {
        case .connecting: .yellow
        case .connected: .green
        case .closed: .gray
        }
    }
}
