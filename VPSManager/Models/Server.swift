import Foundation
import SwiftData

@Model
final class Server {
    @Attribute(.unique) var id: UUID
    var name: String
    var host: String
    var port: Int
    var username: String
    /// `SSHKeyRecord.id` of the key used to log in to this server.
    var keyID: UUID?
    /// Pinned host key in OpenSSH public key format (`ssh-ed25519 AAAA...`).
    var hostKey: String?
    var monitoringEnabled: Bool
    /// Seconds between monitoring ticks.
    var monitoringInterval: Int
    var createdAt: Date
    /// Allows legacy SSH algorithms (SHA-1 `ssh-rsa`, DH group14, AES-CTR) for old servers. Off by default.
    var compatibilityMode: Bool = false
    /// Fingerprint (`SHA256:…`) of the ssh-agent identity used instead of an app key; `nil` means "use `keyID`".
    var agentKeyFingerprint: String?

    init(
        id: UUID = UUID(),
        name: String,
        host: String,
        port: Int = 22,
        username: String,
        keyID: UUID? = nil,
        hostKey: String? = nil,
        monitoringEnabled: Bool = true,
        monitoringInterval: Int = 10,
        createdAt: Date = .now,
        compatibilityMode: Bool = false,
        agentKeyFingerprint: String? = nil
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.username = username
        self.keyID = keyID
        self.hostKey = hostKey
        self.monitoringEnabled = monitoringEnabled
        self.monitoringInterval = monitoringInterval
        self.createdAt = createdAt
        self.compatibilityMode = compatibilityMode
        self.agentKeyFingerprint = agentKeyFingerprint
    }

    var config: ServerConfig {
        ServerConfig(
            id: id,
            name: name,
            host: host,
            port: port,
            username: username,
            keyID: keyID,
            hostKey: hostKey,
            monitoringEnabled: monitoringEnabled,
            monitoringInterval: monitoringInterval,
            compatibilityMode: compatibilityMode,
            agentKeyFingerprint: agentKeyFingerprint
        )
    }
}

/// Immutable, `Sendable` snapshot of a `Server`, safe to hand to background tasks.
struct ServerConfig: Identifiable, Hashable, Sendable {
    let id: UUID
    let name: String
    let host: String
    let port: Int
    let username: String
    let keyID: UUID?
    let hostKey: String?
    let monitoringEnabled: Bool
    let monitoringInterval: Int
    var compatibilityMode: Bool = false
    var agentKeyFingerprint: String?

    var address: String { port == 22 ? "\(username)@\(host)" : "\(username)@\(host):\(port)" }
}
