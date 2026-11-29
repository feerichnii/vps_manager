import XCTest
@testable import VPSManager

final class SSHIntegrationTests: XCTestCase {
    private var sshd: LocalSSHD!
    private let user = NSUserName()

    override func setUpWithError() throws {
        sshd = try LocalSSHD(authorizedKeys: [TestKeys.ed25519Line])
    }

    override func tearDown() {
        sshd?.stop()
    }

    private func connect(
        auth: SSHAuth? = nil,
        pinned: String? = nil,
        prompter: HostKeyPrompter? = nil
    ) async throws -> SSHConnection {
        try await SSHConnection.connect(
            host: "127.0.0.1",
            port: sshd.port,
            username: user,
            auth: auth ?? .key(KeyMaterial(pem: TestKeys.ed25519PEM)),
            pinnedHostKey: pinned,
            prompter: prompter
        )
    }

    func testRunCollectsOutputAndExitCode() async throws {
        let connection = try await connect(pinned: sshd.hostKeyLine)
        defer { Task { await connection.close() } }

        let ok = try await connection.run("echo hello; echo oops >&2")
        XCTAssertEqual(ok.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "hello")
        XCTAssertEqual(ok.stderr.trimmingCharacters(in: .whitespacesAndNewlines), "oops")
        XCTAssertEqual(ok.exitCode, 0)

        let failed = try await connection.run("echo partial; exit 3")
        XCTAssertEqual(failed.exitCode, 3)
        XCTAssertTrue(failed.stdout.contains("partial"))
    }

    func testRunTimesOut() async throws {
        let connection = try await connect(pinned: sshd.hostKeyLine)
        defer { Task { await connection.close() } }
        do {
            _ = try await connection.run("sleep 5", timeout: 1)
            XCTFail("expected timeout")
        } catch let error as SSHError {
            guard case .timeout = error else { return XCTFail("wrong error \(error)") }
        }
    }

    func testHostKeyMismatchIsDetected() async throws {
        let other = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILtPyVj1d52pbegSzfXntd05PYO7nAIttmq6CK/2GgDj"
        do {
            _ = try await connect(pinned: other)
            XCTFail("expected mismatch")
        } catch let error as SSHError {
            guard case .hostKeyMismatch = error else { return XCTFail("wrong error \(error)") }
        }
    }

    func testTrustOnFirstUseAcceptsAndReturnsKey() async throws {
        let seen = Box<HostKeyChallenge?>(nil)
        let connection = try await connect(prompter: { challenge in
            seen.value = challenge
            return true
        })
        defer { Task { await connection.close() } }
        let expected = try OpenSSHPublicInfo(authorizedKeysLine: try sshd.hostKeyLine)
        XCTAssertEqual(seen.value?.fingerprint, expected.fingerprint)
        let accepted = try OpenSSHPublicInfo(authorizedKeysLine: try XCTUnwrap(connection.acceptedHostKey))
        XCTAssertEqual(accepted.blob, expected.blob)
    }

    func testTrustOnFirstUseRejection() async throws {
        do {
            _ = try await connect(prompter: { _ in false })
            XCTFail("expected rejection")
        } catch let error as SSHError {
            XCTAssertEqual(error, .hostKeyRejected)
        }
    }

    func testUnknownHostKeyWithoutPrompterIsRefused() async throws {
        do {
            _ = try await connect()
            XCTFail("expected refusal")
        } catch let error as SSHError {
            XCTAssertEqual(error, .hostKeyUnverifiable)
        }
    }

    func testWrongKeyFailsAuthentication() async throws {
        do {
            _ = try await connect(auth: .key(KeyMaterial.generateEd25519(comment: "x")), pinned: sshd.hostKeyLine)
            XCTFail("expected auth failure")
        } catch let error as SSHError {
            XCTAssertEqual(error, .authenticationFailed)
        }
    }

    func testPoolReusesAndReconnects() async throws {
        let keyID = UUID()
        let learned = Box<String?>(nil)
        let pool = SSHConnectionPool(
            keyProvider: { id in
                XCTAssertEqual(id, keyID)
                return KeyMaterial(pem: TestKeys.ed25519PEM)
            },
            prompter: { _ in true },
            onHostKeyLearned: { _, line in learned.value = line }
        )
        let server = ServerConfig(
            id: UUID(), name: "local", host: "127.0.0.1", port: sshd.port, username: user,
            keyID: keyID, hostKey: nil, monitoringEnabled: false, monitoringInterval: 10
        )

        let first = try await pool.run("echo one", on: server)
        XCTAssertEqual(first.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "one")
        XCTAssertNotNil(learned.value, "TOFU should report the learned host key")

        let c1 = try await pool.connection(for: server)
        let c2 = try await pool.connection(for: server)
        XCTAssertTrue(c1 === c2, "connection must be reused")

        await c1.close()
        try await Task.sleep(for: .milliseconds(200))
        let second = try await pool.run("echo two", on: server)
        XCTAssertEqual(second.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "two")
        let c3 = try await pool.connection(for: server)
        XCTAssertFalse(c1 === c3, "stale connection must be replaced")

        await pool.disconnectAll()
    }

    func testPoolConcurrentCallersShareOneConnection() async throws {
        let pool = SSHConnectionPool(keyProvider: { _ in KeyMaterial(pem: TestKeys.ed25519PEM) }, prompter: { _ in true })
        let server = ServerConfig(
            id: UUID(), name: "local", host: "127.0.0.1", port: sshd.port, username: user,
            keyID: UUID(), hostKey: try sshd.hostKeyLine, monitoringEnabled: false, monitoringInterval: 10
        )
        let connections = try await withThrowingTaskGroup(of: SSHConnection.self) { group in
            for _ in 0..<5 { group.addTask { try await pool.connection(for: server) } }
            var result: [SSHConnection] = []
            for try await c in group { result.append(c) }
            return result
        }
        XCTAssertEqual(Set(connections.map(ObjectIdentifier.init)).count, 1)
        await pool.disconnectAll()
    }

    func testInstallScriptOverSSHWritesAuthorizedKeys() async throws {
        // Run the real install script against a temporary HOME through SSH.
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("vpsm-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let connection = try await connect(pinned: sshd.hostKeyLine)
        defer { Task { await connection.close() } }

        let script = try AuthorizedKeys.installScript(publicKeyLine: TestKeys.rsaPublicLine)
        let result = try await connection.run("HOME=\(shellQuote(home.path)) \(script)")
        XCTAssertEqual(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "INSTALLED", result.combinedOutput)
        let content = try String(contentsOf: home.appendingPathComponent(".ssh/authorized_keys"), encoding: .utf8)
        XCTAssertEqual(content, TestKeys.rsaPublicLine + "\n")
    }
}

/// Test helper. `@unchecked Sendable`: `_value` is only accessed under `lock`.
final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ value: T) { _value = value }
    var value: T {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}
