import AppKit
import Foundation

/// Settings the LaunchAgent needs to hold the tunnel. The private key stays in the Keychain.
struct TunnelServiceConfig: Codable, Sendable, Equatable {
    var serverID: UUID
    var name: String
    var host: String
    var port: Int
    var username: String
    var hostKey: String
    var keyID: UUID?
    var agentKeyFingerprint: String?
    var agentSocket: String?
    var compatibilityMode: Bool
    var localPort: Int
    var remotePort: Int

    init(ingress: ServerConfig, localPort: Int, remotePort: Int, agentSocket: String?) {
        serverID = ingress.id
        name = ingress.name
        host = ingress.host
        port = ingress.port
        username = ingress.username
        hostKey = ingress.hostKey ?? ""
        keyID = ingress.keyID
        agentKeyFingerprint = ingress.agentKeyFingerprint
        self.agentSocket = agentSocket
        compatibilityMode = ingress.compatibilityMode
        self.localPort = localPort
        self.remotePort = remotePort
    }

    var server: ServerConfig {
        ServerConfig(
            id: serverID, name: name, host: host, port: port, username: username, keyID: keyID,
            hostKey: hostKey, monitoringEnabled: false, monitoringInterval: 10,
            compatibilityMode: compatibilityMode, agentKeyFingerprint: agentKeyFingerprint
        )
    }
}

/// Headless tunnel held by launchd after the app installs «Работать как служба».
/// It logs in the same way the app does: the ingress app key from the Keychain, or the selected ssh-agent key.
enum TunnelServiceProcess {
    static let argument = "--tunnel-service"

    /// Returns true when this process was started as the tunnel service and has finished running.
    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: argument), args.indices.contains(index + 1) else { return false }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let path = args[index + 1]
        let finished = DispatchSemaphore(value: 0)
        Task.detached {
            await run(configPath: path)
            finished.signal()
        }
        finished.wait()
        return true
    }

    private static func run(configPath: String) async {
        let config: TunnelServiceConfig
        do {
            config = try JSONDecoder().decode(TunnelServiceConfig.self, from: Data(contentsOf: URL(fileURLWithPath: configPath)))
        } catch {
            log("не удалось прочитать настройки службы: \(error.localizedDescription)")
            exit(1)
        }
        let engine = TunnelEngine()
        engine.activate(generation: 1)
        do {
            try await engine.listen(port: config.localPort, generation: 1)
        } catch {
            log("не удалось открыть порт \(config.localPort): \(error.localizedDescription)")
            exit(1)
        }
        let socket = config.agentSocket
        let pool = SSHConnectionPool(
            keyProvider: { try KeychainStore.shared.key(id: $0) },
            agentSocket: { socket ?? SSHAgentClient.defaultSocketPath() }
        )
        var backoff: UInt64 = 1
        while !Task.isCancelled {
            do {
                let connection = try await pool.dedicatedConnection(for: config.server, eventLoopGroup: engine.group)
                engine.setConnection(connection, remotePort: config.remotePort, generation: 1)
                backoff = 1
                log("туннель подключён к \(config.host)")
                while connection.isConnected {
                    try await Task.sleep(for: .seconds(15))
                    let check = try await connection.run("true", timeout: 10)
                    guard check.succeeded else { break }
                }
                engine.clearConnection(generation: 1)
                await connection.close()
                log("соединение с ingress закрыто, переподключаюсь")
            } catch {
                engine.clearConnection(generation: 1)
                log("ingress недоступен: \(error.localizedDescription)")
                try? await Task.sleep(for: .seconds(backoff))
                backoff = min(backoff * 2, 30)
            }
        }
    }

    private static func log(_ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        let url = TunnelAgentPaths.log
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path) {
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            }
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }
}
