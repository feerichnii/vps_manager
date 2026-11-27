import Citadel
import Foundation
import NIOCore

struct ExecResult: Sendable, Equatable {
    var stdout: String
    var stderr: String
    var exitCode: Int
    var duration: TimeInterval
    /// `true` if output exceeded the size cap and was cut.
    var truncated: Bool = false

    var succeeded: Bool { exitCode == 0 }
    /// stdout, then stderr, trimmed.
    var combinedOutput: String {
        [stdout, stderr].filter { !$0.isEmpty }.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum SSHAuth: Sendable {
    case password(String)
    case key(KeyMaterial)

    func factory(username: String) throws -> @Sendable () -> SSHAuthenticationMethod {
        switch self {
        case .password(let password):
            return { SSHAuthenticationMethod.passwordBased(username: username, password: password) }
        case .key(let material):
            return try material.makeAuthenticationFactory(username: username)
        }
    }
}

/// One established, authenticated SSH connection.
final class SSHConnection: @unchecked Sendable {
    let client: SSHClient
    /// Host key accepted during the handshake (`ssh-ed25519 AAAA...`).
    let acceptedHostKey: String?

    private init(client: SSHClient, acceptedHostKey: String?) {
        self.client = client
        self.acceptedHostKey = acceptedHostKey
    }

    var isConnected: Bool { client.isConnected }

    static func connect(
        host: String,
        port: Int,
        username: String,
        auth: SSHAuth,
        pinnedHostKey: String?,
        prompter: HostKeyPrompter?,
        connectTimeout: Int64 = 15
    ) async throws -> SSHConnection {
        let verifier = HostKeyVerifier(host: host, port: port, pinnedKeyLine: pinnedHostKey, prompter: prompter)
        let factory: @Sendable () -> SSHAuthenticationMethod
        do {
            factory = try auth.factory(username: username)
        } catch {
            throw SSHError.keyUnavailable(describe(error))
        }

        var settings = SSHClientSettings(
            host: host,
            port: port,
            authenticationMethod: factory,
            hostKeyValidator: .custom(verifier)
        )
        settings.algorithms = .all
        settings.connectTimeout = .seconds(connectTimeout)

        do {
            let client = try await SSHClient.connect(to: settings)
            return SSHConnection(client: client, acceptedHostKey: verifier.acceptedKeyLine)
        } catch {
            // Prefer the precise host-key failure over NIO's generic error.
            throw verifier.failure ?? SSHError.map(error)
        }
    }

    /// Runs a command and collects stdout/stderr and the exit code. A non-zero exit code is not an error.
    func run(_ command: String, timeout: TimeInterval = 30, maxOutput: Int = 4_000_000) async throws -> ExecResult {
        try await withThrowingTaskGroup(of: ExecResult.self) { group in
            group.addTask { try await self.collect(command, maxOutput: maxOutput) }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw SSHError.timeout("команда не завершилась за \(Int(timeout)) с")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw SSHError.connectionFailed("пустой результат")
            }
            return first
        }
    }

    private func collect(_ command: String, maxOutput: Int) async throws -> ExecResult {
        let start = Date()
        var out = Data()
        var err = Data()
        var truncated = false
        var exitCode = 0

        do {
            let stream = try await client.executeCommandStream(command)
            for try await chunk in stream {
                switch chunk {
                case .stdout(let buffer):
                    append(buffer, to: &out, total: out.count + err.count, max: maxOutput, truncated: &truncated)
                case .stderr(let buffer):
                    append(buffer, to: &err, total: out.count + err.count, max: maxOutput, truncated: &truncated)
                }
            }
        } catch let failed as SSHClient.CommandFailed {
            exitCode = failed.exitCode
        }

        return ExecResult(
            stdout: String(decoding: out, as: UTF8.self),
            stderr: String(decoding: err, as: UTF8.self),
            exitCode: exitCode,
            duration: Date().timeIntervalSince(start),
            truncated: truncated
        )
    }

    private func append(_ buffer: ByteBuffer, to data: inout Data, total: Int, max: Int, truncated: inout Bool) {
        let room = max - total
        guard room > 0 else {
            truncated = true
            return
        }
        let bytes = buffer.readableBytesView
        if bytes.count > room {
            data.append(contentsOf: bytes.prefix(room))
            truncated = true
        } else {
            data.append(contentsOf: bytes)
        }
    }

    func close() async {
        try? await client.close()
    }
}
