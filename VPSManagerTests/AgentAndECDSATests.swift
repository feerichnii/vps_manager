import XCTest
@testable import VPSManager

/// ECDSA keys (unencrypted) and login through a real `ssh-agent` against a local unprivileged sshd.
final class AgentAndECDSATests: XCTestCase {
    private var directory: URL!
    private var agent: Process?
    private var socket: String!
    private var sshd: LocalSSHD?

    override func setUpWithError() throws {
        // Unix socket paths are limited to ~104 bytes, so keep it short.
        let short = String(UUID().uuidString.prefix(8))
        directory = URL(fileURLWithPath: "/tmp/vpsm-\(short)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        socket = directory.appendingPathComponent("agent.sock").path
    }

    override func tearDown() {
        sshd?.stop()
        agent?.terminate()
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: helpers

    private func run(_ tool: String, _ arguments: [String], environment: [String: String] = [:]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        for (k, v) in environment { env[k] = v }
        process.environment = env
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "\(tool) \(arguments)")
    }

    private struct GeneratedKey {
        let pem: String
        let publicLine: String
        let path: String
    }

    private func generateKey(type: String, bits: Int? = nil, name: String) throws -> GeneratedKey {
        let path = directory.appendingPathComponent(name).path
        var args = ["-q", "-t", type, "-N", "", "-f", path, "-C", name]
        if let bits { args += ["-b", String(bits)] }
        try run("/usr/bin/ssh-keygen", args)
        return GeneratedKey(
            pem: try String(contentsOfFile: path, encoding: .utf8),
            publicLine: try String(contentsOfFile: path + ".pub", encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
            path: path
        )
    }

    private func startAgent() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-agent")
        process.arguments = ["-D", "-a", socket]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        agent = process
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: socket) {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: socket), "ssh-agent did not start")
    }

    private func addToAgent(_ key: GeneratedKey) throws {
        try run("/usr/bin/ssh-add", [key.path], environment: ["SSH_AUTH_SOCK": socket])
    }

    private func login(auth: SSHAuth, sshd: LocalSSHD) async throws -> String {
        let connection = try await SSHConnection.connect(
            host: "127.0.0.1", port: sshd.port, username: NSUserName(), auth: auth,
            pinnedHostKey: try sshd.hostKeyLine, prompter: nil
        )
        defer { Task { await connection.close() } }
        let result = try await connection.run("echo logged-in")
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: ECDSA

    func testECDSAKeysOfAllCurvesLogIn() async throws {
        for bits in [256, 384, 521] {
            let key = try generateKey(type: "ecdsa", bits: bits, name: "ec\(bits)")
            let parsed = try OpenSSHKeyParser.parsePrivateKey(pem: key.pem)
            XCTAssertEqual(parsed.publicInfo.type, "ecdsa-sha2-nistp\(bits)")
            XCTAssertTrue(SystemSSH.isSupportedKeyType(parsed.publicInfo.type))

            let server = try LocalSSHD(authorizedKeys: [key.publicLine])
            defer { server.stop() }
            let output = try await login(auth: .key(KeyMaterial(pem: key.pem)), sshd: server)
            XCTAssertEqual(output, "logged-in", "nistp\(bits)")
        }
    }

    func testEncryptedECDSAIsRejectedWithClearError() throws {
        let path = directory.appendingPathComponent("enc").path
        try run("/usr/bin/ssh-keygen", ["-q", "-t", "ecdsa", "-b", "256", "-N", "secret", "-f", path])
        let pem = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertThrowsError(try KeyMaterial(pem: pem, passphrase: "secret").makeAuthenticationFactory(username: "u")) { error in
            XCTAssertTrue(error.localizedDescription.contains("ECDSA"), "\(error)")
        }
    }

    // MARK: ssh-agent

    func testAgentSignsForEd25519AndECDSA() async throws {
        try startAgent()
        let ed = try generateKey(type: "ed25519", name: "ed")
        let ec = try generateKey(type: "ecdsa", bits: 256, name: "ec")
        try addToAgent(ed)
        try addToAgent(ec)
        let server = try LocalSSHD(authorizedKeys: [ed.publicLine, ec.publicLine])
        sshd = server

        let identities = try SSHAgentClient.listIdentities(socketPath: socket)
        XCTAssertEqual(identities.count, 2)
        for identity in identities {
            XCTAssertTrue(AgentAuthentication.isSupported(keyType: identity.info.type))
            let output = try await login(auth: .agent(identity.info, socketPath: socket), sshd: server)
            XCTAssertEqual(output, "logged-in", identity.info.type)
        }
    }

    func testAgentKeyNotAuthorizedOnServerFails() async throws {
        try startAgent()
        let key = try generateKey(type: "ed25519", name: "unauthorized")
        try addToAgent(key)
        let server = try LocalSSHD(authorizedKeys: [TestKeys.ed25519Line])
        sshd = server
        let identity = try XCTUnwrap(SSHAgentClient.listIdentities(socketPath: socket).first)
        do {
            _ = try await login(auth: .agent(identity.info, socketPath: socket), sshd: server)
            XCTFail("expected auth failure")
        } catch let error as SSHError {
            XCTAssertEqual(error, .authenticationFailed)
        }
    }

    func testPoolUsesAgentAndReportsMissingKeyOrAgent() async throws {
        try startAgent()
        let key = try generateKey(type: "ed25519", name: "pool")
        try addToAgent(key)
        let server = try LocalSSHD(authorizedKeys: [key.publicLine])
        sshd = server
        let fingerprint = try OpenSSHPublicInfo(authorizedKeysLine: key.publicLine).fingerprint

        func config(_ fingerprint: String?) throws -> ServerConfig {
            ServerConfig(
                id: UUID(), name: "agent", host: "127.0.0.1", port: server.port, username: NSUserName(),
                keyID: nil, hostKey: try server.hostKeyLine, monitoringEnabled: false, monitoringInterval: 10,
                agentKeyFingerprint: fingerprint
            )
        }
        let socket = self.socket!
        let pool = SSHConnectionPool(keyProvider: { _ in throw SSHError.noKeyConfigured }, agentSocket: { socket })

        let ok = try await pool.run("echo via-agent", on: try config(fingerprint))
        XCTAssertEqual(ok.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "via-agent")
        let probe = try await pool.probe(try config(fingerprint))
        XCTAssertTrue(probe)

        do {
            _ = try await pool.run("true", on: try config("SHA256:doesnotexist"))
            XCTFail("expected missing key")
        } catch let error as SSHError {
            XCTAssertEqual(error, .agentKeyMissing)
        }
        await pool.disconnectAll()

        let deadPool = SSHConnectionPool(
            keyProvider: { _ in throw SSHError.noKeyConfigured },
            agentSocket: { "/tmp/vpsm-no-such-agent.sock" }
        )
        do {
            _ = try await deadPool.run("true", on: try config(fingerprint))
            XCTFail("expected agent unavailable")
        } catch let error as SSHError {
            guard case .agentUnavailable = error else { return XCTFail("wrong error \(error)") }
        }
    }

    func testRSAIdentityIsRejectedForAgentLogin() throws {
        let identity = try OpenSSHPublicInfo(authorizedKeysLine: TestKeys.rsaPublicLine)
        XCTAssertFalse(AgentAuthentication.isSupported(keyType: identity.type))
        XCTAssertThrowsError(try AgentAuthentication.privateKey(for: identity, socketPath: "/tmp/none"))
    }
}
