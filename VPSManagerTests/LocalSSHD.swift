import Foundation
import XCTest

/// Spawns an unprivileged OpenSSH server on localhost (key auth only) for integration tests.
final class LocalSSHD {
    let port: Int
    let directory: URL
    private let process = Process()

    var hostKeyLine: String {
        get throws {
            let line = try String(contentsOf: directory.appendingPathComponent("hostkey.pub"), encoding: .utf8)
            return line.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    init(authorizedKeys: [String], authorizedKeysFile: URL? = nil, extraConfig: String = "") throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/sbin/sshd") else {
            throw XCTSkip("sshd недоступен")
        }
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("vpsm-sshd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        port = Int.random(in: 20000...40000)

        let keygen = Process()
        keygen.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        keygen.arguments = ["-q", "-t", "ed25519", "-N", "", "-f", directory.appendingPathComponent("hostkey").path]
        try keygen.run()
        keygen.waitUntilExit()
        guard keygen.terminationStatus == 0 else { throw XCTSkip("ssh-keygen не сработал") }

        let keysFile = authorizedKeysFile ?? directory.appendingPathComponent("authorized_keys")
        try FileManager.default.createDirectory(
            at: keysFile.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try authorizedKeys.joined(separator: "\n").appending("\n")
            .write(to: keysFile, atomically: true, encoding: .utf8)

        let config = """
        Port \(port)
        ListenAddress 127.0.0.1
        HostKey \(directory.path)/hostkey
        PidFile \(directory.path)/sshd.pid
        AuthorizedKeysFile \(keysFile.path)
        PasswordAuthentication no
        PubkeyAuthentication yes
        UsePAM no
        StrictModes no
        \(extraConfig)
        """
        let configURL = directory.appendingPathComponent("sshd_config")
        try config.write(to: configURL, atomically: true, encoding: .utf8)

        process.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
        process.arguments = ["-D", "-e", "-f", configURL.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()

        // Wait until the port accepts connections.
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if Self.canConnect(port: port) { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
        stop()
        throw XCTSkip("sshd не запустился без привилегий")
    }

    func stop() {
        if process.isRunning { process.terminate() }
        try? FileManager.default.removeItem(at: directory)
    }

    private static func canConnect(port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }
}
