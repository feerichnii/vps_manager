import Citadel
import Foundation

/// Keeps one reusable SSH connection per server and reconnects when it goes stale.
actor SSHConnectionPool {
    typealias KeyProvider = @Sendable (UUID) throws -> KeyMaterial
    typealias HostKeyLearned = @Sendable (UUID, String) async -> Void

    private let keyProvider: KeyProvider
    private let prompter: HostKeyPrompter?
    private let onHostKeyLearned: HostKeyLearned?

    private var connections: [UUID: SSHConnection] = [:]
    private var pending: [UUID: Task<SSHConnection, Error>] = [:]
    /// Host keys accepted at runtime that may not yet be reflected in the (stale) `ServerConfig` snapshots.
    private var learnedHostKeys: [UUID: String] = [:]

    init(
        keyProvider: @escaping KeyProvider,
        prompter: HostKeyPrompter? = nil,
        onHostKeyLearned: HostKeyLearned? = nil
    ) {
        self.keyProvider = keyProvider
        self.prompter = prompter
        self.onHostKeyLearned = onHostKeyLearned
    }

    func connection(for server: ServerConfig) async throws -> SSHConnection {
        if let existing = connections[server.id] {
            if existing.isConnected { return existing }
            connections[server.id] = nil
        }
        if let inFlight = pending[server.id] {
            return try await inFlight.value
        }

        let task = Task { try await self.establish(server) }
        pending[server.id] = task
        defer { pending[server.id] = nil }

        let connection = try await task.value
        connections[server.id] = connection
        return connection
    }

    /// Runs a command on the server, transparently reconnecting once if the cached connection was stale.
    func run(_ command: String, on server: ServerConfig, timeout: TimeInterval = 30) async throws -> ExecResult {
        var attempt = 0
        while true {
            let connection = try await connection(for: server)
            do {
                return try await connection.run(command, timeout: timeout)
            } catch {
                attempt += 1
                if attempt < 2, Self.isStale(error, connection: connection) {
                    drop(server.id, ifSameAs: connection)
                    continue
                }
                if !connection.isConnected { drop(server.id, ifSameAs: connection) }
                throw SSHError.map(error)
            }
        }
    }

    /// Forgets cached connection and learned host key for a server (e.g. after "reset host key" or deleting it).
    func forget(_ serverID: UUID) async {
        learnedHostKeys[serverID] = nil
        pending[serverID]?.cancel()
        pending[serverID] = nil
        if let connection = connections.removeValue(forKey: serverID) {
            await connection.close()
        }
    }

    func disconnectAll() async {
        for task in pending.values { task.cancel() }
        pending.removeAll()
        let all = connections.values
        connections.removeAll()
        for connection in all { await connection.close() }
    }

    // MARK: - Private

    private func establish(_ server: ServerConfig) async throws -> SSHConnection {
        guard let keyID = server.keyID else { throw SSHError.noKeyConfigured }
        let material: KeyMaterial
        do {
            material = try keyProvider(keyID)
        } catch {
            throw SSHError.keyUnavailable(describe(error))
        }

        let pinned = learnedHostKeys[server.id] ?? server.hostKey
        let connection = try await SSHConnection.connect(
            host: server.host,
            port: server.port,
            username: server.username,
            auth: .key(material),
            pinnedHostKey: pinned,
            prompter: prompter
        )
        if pinned == nil, let accepted = connection.acceptedHostKey {
            learnedHostKeys[server.id] = accepted
            await onHostKeyLearned?(server.id, accepted)
        }
        return connection
    }

    private func drop(_ id: UUID, ifSameAs connection: SSHConnection) {
        if connections[id] === connection { connections[id] = nil }
        Task { await connection.close() }
    }

    private static func isStale(_ error: Error, connection: SSHConnection) -> Bool {
        if !connection.isConnected { return true }
        if case CitadelError.channelCreationFailed = error { return true }
        if case SSHClientError.channelCreationFailed = error { return true }
        return false
    }
}
