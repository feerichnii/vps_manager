import Darwin
import Foundation

enum TunnelAgentError: LocalizedError {
    case needsAgentKey
    case noAgentSocket
    case noHostKey
    case invalidTarget(String)
    case launchctl(String)

    var errorDescription: String? {
        switch self {
        case .needsAgentKey:
            "Служба туннеля входит на ingress только по ключу из ssh-agent. В настройках ingress выберите ключ из ssh-agent."
        case .noAgentSocket:
            "ssh-agent не запущен: служба туннеля не сможет войти на ingress."
        case .noHostKey:
            "У ingress нет закреплённого host key: сначала подключитесь к серверу из приложения."
        case .invalidTarget(let what):
            "Некорректный адрес ingress (\(what)): служба не будет его использовать."
        case .launchctl(let output):
            "launchctl не смог запустить службу: \(output)"
        }
    }
}

/// Everything the LaunchAgent needs to hold the chain tunnel: `/usr/bin/ssh -N -L` from the local SOCKS port to
/// mihomo on the ingress. Logs in through the user's ssh-agent (the private key never leaves it) and pins the host key
/// the app already confirmed, so the agent never trusts a key it has not seen.
struct TunnelAgentSpec: Sendable, Equatable {
    let host: String
    let port: Int
    let user: String
    /// `<type> <base64>` of the ingress host key, without comment.
    let hostKeyLine: String
    let agentSocket: String
    let localPort: Int
    let remotePort: Int

    init(ingress: ServerConfig, localPort: Int, remotePort: Int, agentSocket: String?) throws {
        guard ingress.agentKeyFingerprint != nil else { throw TunnelAgentError.needsAgentKey }
        guard let agentSocket, !agentSocket.isEmpty else { throw TunnelAgentError.noAgentSocket }
        guard let hostKey = ingress.hostKey else { throw TunnelAgentError.noHostKey }
        let tokens = hostKey.split(whereSeparator: \.isWhitespace)
        guard tokens.count >= 2 else { throw TunnelAgentError.noHostKey }
        // ssh reads a leading dash as an option, so such a name would be an option injection.
        guard !ingress.host.isEmpty, !ingress.host.hasPrefix("-"), !ingress.username.isEmpty, !ingress.username.hasPrefix("-") else {
            throw TunnelAgentError.invalidTarget(ingress.host)
        }
        guard (1...65535).contains(ingress.port), (1...65535).contains(localPort), (1...65535).contains(remotePort) else {
            throw TunnelAgentError.invalidTarget("порт")
        }
        host = ingress.host
        port = ingress.port
        user = ingress.username
        hostKeyLine = "\(tokens[0]) \(tokens[1])"
        self.agentSocket = agentSocket
        self.localPort = localPort
        self.remotePort = remotePort
    }

    /// OpenSSH `known_hosts` entry for the ingress: a bare host on port 22, `[host]:port` elsewhere.
    var knownHostsLine: String {
        (port == 22 ? host : "[\(host)]:\(port)") + " " + hostKeyLine
    }

    func sshArguments(knownHostsPath: String) -> [String] {
        [
            "-N", "-T",
            "-o", "BatchMode=yes",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3",
            "-o", "ConnectTimeout=15",
            "-o", "StrictHostKeyChecking=yes",
            "-o", "UserKnownHostsFile=\(knownHostsPath)",
            "-o", "GlobalKnownHostsFile=/dev/null",
            "-o", "IdentityAgent=\(agentSocket)",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=none",
            "-p", String(port),
            "-L", "127.0.0.1:\(localPort):127.0.0.1:\(remotePort)",
            "\(user)@\(host)",
        ]
    }

    func plistData(knownHostsPath: String, logPath: String) throws -> Data {
        let plist: [String: Any] = [
            "Label": TunnelAgentPaths.label,
            "ProgramArguments": ["/usr/bin/ssh"] + sshArguments(knownHostsPath: knownHostsPath),
            "RunAtLoad": true,
            // launchd restarts ssh whenever it exits; the throttle keeps a dead ingress from being hammered.
            "KeepAlive": true,
            "ThrottleInterval": 10,
            "StandardOutPath": logPath,
            "StandardErrorPath": logPath,
        ]
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }
}

enum TunnelAgentPaths {
    static let label = "com.feerichnii.VPSManager.tunnel"

    static var plist: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/LaunchAgents/\(label).plist")
    }

    static var knownHosts: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/VPSManager/tunnel/known_hosts")
    }

    static var log: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/VPSManager/tunnel.log")
    }
}

/// Installs and removes the tunnel LaunchAgent. Actor-isolated, but callers still have to order install and remove
/// themselves (the actor is reentrant across `await`): `TunnelService` queues them.
actor TunnelAgent {
    private var domain: String { "gui/\(getuid())" }

    /// Replaces any earlier copy of the agent and starts it now; launchd then keeps it running and loads it at login.
    func install(_ spec: TunnelAgentSpec) async throws {
        let fileManager = FileManager.default
        for url in [TunnelAgentPaths.plist, TunnelAgentPaths.knownHosts, TunnelAgentPaths.log] {
            try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try Data((spec.knownHostsLine + "\n").utf8).write(to: TunnelAgentPaths.knownHosts, options: .atomic)
        let data = try spec.plistData(
            knownHostsPath: TunnelAgentPaths.knownHosts.path(percentEncoded: false),
            logPath: TunnelAgentPaths.log.path(percentEncoded: false)
        )
        try data.write(to: TunnelAgentPaths.plist, options: .atomic)

        _ = await Launchctl.run(["bootout", "\(domain)/\(TunnelAgentPaths.label)"])
        var result = await Launchctl.run(["bootstrap", domain, TunnelAgentPaths.plist.path(percentEncoded: false)])
        // bootout returns before launchd has fully forgotten the job; a fast bootstrap can still see it.
        for _ in 0..<3 where result.status != 0 {
            try await Task.sleep(for: .seconds(1))
            result = await Launchctl.run(["bootstrap", domain, TunnelAgentPaths.plist.path(percentEncoded: false)])
        }
        guard result.status == 0 else { throw TunnelAgentError.launchctl(result.output) }
    }

    /// Stops the agent and removes it, so it does not come back at the next login.
    func remove() async {
        _ = await Launchctl.run(["bootout", "\(domain)/\(TunnelAgentPaths.label)"])
        try? FileManager.default.removeItem(at: TunnelAgentPaths.plist)
        try? FileManager.default.removeItem(at: TunnelAgentPaths.knownHosts)
    }
}

enum Launchctl {
    static func run(_ arguments: [String]) async -> (status: Int32, output: String) {
        await ToolRunner.run("/bin/launchctl", arguments)
    }
}

enum ToolRunner {
    static func run(_ executable: String, _ arguments: [String]) async -> (status: Int32, output: String) {
        await Task.detached { () -> (status: Int32, output: String) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
            } catch {
                return (-1, describe(error))
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }.value
    }
}

/// Is anything accepting connections on 127.0.0.1:`port`? Non-blocking connect with a poll timeout.
enum TunnelProbe {
    static func isListening(port: Int, timeoutMS: Int32 = 2000) async -> Bool {
        await Task.detached { () -> Bool in
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return false }
            defer { _ = close(fd) }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)

            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = UInt16(clamping: port).bigEndian
            address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let connected = withUnsafePointer(to: address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if connected == 0 { return true }
            guard errno == EINPROGRESS else { return false }

            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&descriptor, 1, timeoutMS) == 1 else { return false }
            var socketError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length)
            return socketError == 0
        }.value
    }
}

/// Who holds the local tunnel port. `connect()` alone proves only that something listens, so the owner is checked
/// against the launchd job the app installed.
enum ListenerOwner: Equatable, Sendable {
    case none
    case service(pid: Int32)
    case foreign(pids: [Int32])
    case serviceNotRunning(pids: [Int32])
}

enum ListenerInspector {
    static func owner(port: Int) async -> ListenerOwner {
        let pids = await listenerPIDs(port: port)
        guard !pids.isEmpty else { return .none }
        guard let job = await jobPID() else { return .serviceNotRunning(pids: pids) }
        return pids.contains(job) && pids.count == 1 ? .service(pid: job) : .foreign(pids: pids)
    }

    static func listenerPIDs(port: Int) async -> [Int32] {
        let result = await ToolRunner.run("/usr/sbin/lsof", ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fp"])
        return parseLsofPIDs(result.output)
    }

    static func jobPID() async -> Int32? {
        let result = await Launchctl.run(["print", "gui/\(getuid())/\(TunnelAgentPaths.label)"])
        guard result.status == 0 else { return nil }
        return parseLaunchctlPID(result.output)
    }

    /// `lsof -Fp` prints one `p<pid>` line per process.
    static func parseLsofPIDs(_ output: String) -> [Int32] {
        output.split(whereSeparator: \.isNewline)
            .filter { $0.hasPrefix("p") }
            .compactMap { Int32($0.dropFirst()) }
    }

    static func parseLaunchctlPID(_ output: String) -> Int32? {
        for line in output.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("pid = ") { return Int32(trimmed.dropFirst(6)) }
        }
        return nil
    }
}
