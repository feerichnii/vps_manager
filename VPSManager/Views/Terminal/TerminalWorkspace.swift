import Foundation
import Observation

/// The set of terminal tabs open for one server. Lives in `AppServices`, so sessions survive tab switches.
@MainActor
@Observable
final class TerminalWorkspace {
    private(set) var sessions: [TerminalSession] = []
    var selectedID: TerminalSession.ID?
    private var counter = 0

    private let serverProvider: @MainActor () -> ServerConfig
    private let pool: SSHConnectionPool
    private let logStore: LogStore

    init(serverProvider: @escaping @MainActor () -> ServerConfig, pool: SSHConnectionPool, logStore: LogStore) {
        self.serverProvider = serverProvider
        self.pool = pool
        self.logStore = logStore
    }

    var selected: TerminalSession? { sessions.first { $0.id == selectedID } }

    @discardableResult
    func addSession() -> TerminalSession {
        counter += 1
        let session = TerminalSession(serverProvider: serverProvider, number: counter, pool: pool, logStore: logStore)
        sessions.append(session)
        selectedID = session.id
        session.start()
        return session
    }

    func close(_ session: TerminalSession) {
        session.close()
        sessions.removeAll { $0.id == session.id }
        if selectedID == session.id { selectedID = sessions.last?.id }
    }

    func closeAll() {
        sessions.forEach { $0.close() }
        sessions.removeAll()
        selectedID = nil
    }
}
