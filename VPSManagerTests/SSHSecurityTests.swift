import Network
import XCTest
@testable import VPSManager

final class SSHSecurityTests: XCTestCase {
    private func connect(
        port: Int,
        pinned: String?,
        prompter: HostKeyPrompter? = nil,
        auth: SSHAuth? = nil,
        handshakeTimeout: TimeInterval = 30,
        compatibilityMode: Bool = false
    ) async throws -> SSHConnection {
        try await SSHConnection.connect(
            host: "127.0.0.1",
            port: port,
            username: NSUserName(),
            auth: auth ?? .key(KeyMaterial(pem: TestKeys.ed25519PEM)),
            pinnedHostKey: pinned,
            prompter: prompter,
            handshakeTimeout: handshakeTimeout,
            compatibilityMode: compatibilityMode
        )
    }

    /// Accepts TCP connections and never says a word, like a hung SSH daemon.
    private func startSilentServer() throws -> (NWListener, Int) {
        let listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        let keep = Box<[NWConnection]>([])
        listener.newConnectionHandler = { connection in
            keep.value.append(connection)
            connection.start(queue: .global())
        }
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.start(queue: .global())
        XCTAssertEqual(ready.wait(timeout: .now() + 5), .success)
        return (listener, Int(listener.port!.rawValue))
    }

    func testSilentServerHitsHandshakeTimeout() async throws {
        let (listener, port) = try startSilentServer()
        defer { listener.cancel() }
        let started = Date()
        do {
            _ = try await connect(port: port, pinned: nil, handshakeTimeout: 1)
            XCTFail("a server that never answers must time out")
        } catch let error as SSHError {
            guard case .timeout = error else { return XCTFail("expected timeout, got \(error)") }
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 6)
    }

    func testTimePassedInPromptDoesNotCountAgainstHandshakeBudget() async throws {
        let sshd = try LocalSSHD(authorizedKeys: [TestKeys.ed25519Line])
        defer { sshd.stop() }
        // The "user" takes 2 s to answer, the budget is 1 s: the paused clock must not fire.
        let connection = try await connect(
            port: sshd.port,
            pinned: nil,
            prompter: { _ in try? await Task.sleep(for: .seconds(2)); return true },
            handshakeTimeout: 1
        )
        XCTAssertTrue(connection.isConnected)
        await connection.close()
    }

    /// A server that only offers a key exchange outside the library's default set.
    func testLegacyOnlyKexIsRefusedUnlessCompatibilityModeIsOn() async throws {
        let sshd = try LocalSSHD(
            authorizedKeys: [TestKeys.ed25519Line],
            extraConfig: "KexAlgorithms diffie-hellman-group14-sha256"
        )
        defer { sshd.stop() }
        let pinned = try sshd.hostKeyLine

        do {
            _ = try await connect(port: sshd.port, pinned: pinned)
            XCTFail("default algorithms must not negotiate a legacy-only key exchange")
        } catch {
            // expected: handshake fails
        }

        let connection = try await connect(port: sshd.port, pinned: pinned, compatibilityMode: true)
        let result = try await connection.run("echo ok", timeout: 10)
        XCTAssertEqual(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "ok")
        await connection.close()
    }

    func testDefaultAlgorithmsStillConnectToModernServer() async throws {
        let sshd = try LocalSSHD(authorizedKeys: [TestKeys.ed25519Line])
        defer { sshd.stop() }
        let connection = try await connect(port: sshd.port, pinned: try sshd.hostKeyLine)
        XCTAssertTrue(connection.isConnected)
        await connection.close()
    }

    func testRSAKeyNeedsCompatibilityMode() async {
        do {
            _ = try await connect(port: 1, pinned: nil, auth: .key(KeyMaterial(pem: TestKeys.rsaPEM)))
            XCTFail("expected error")
        } catch let error as SSHError {
            XCTAssertEqual(error, .rsaRequiresCompatibilityMode)
        } catch {
            XCTFail("wrong error \(error)")
        }
    }

    func testCorruptedPinnedKeyIsRefusedAndNeverFallsBackToPrompt() async throws {
        let sshd = try LocalSSHD(authorizedKeys: [TestKeys.ed25519Line])
        defer { sshd.stop() }
        let asked = Box<Bool>(false)
        do {
            _ = try await connect(port: sshd.port, pinned: "ssh-ed25519 !!!not-base64!!!", prompter: { _ in
                asked.value = true
                return true
            })
            XCTFail("expected refusal")
        } catch let error as SSHError {
            XCTAssertEqual(error, .pinnedHostKeyCorrupted)
        }
        XCTAssertFalse(asked.value, "a corrupted pin must not turn into trust-on-first-use")
    }

    func testEmptyPinCountsAsNoPin() async throws {
        let sshd = try LocalSSHD(authorizedKeys: [TestKeys.ed25519Line])
        defer { sshd.stop() }
        let asked = Box<Bool>(false)
        let connection = try await connect(port: sshd.port, pinned: "  ", prompter: { _ in
            asked.value = true
            return true
        })
        XCTAssertTrue(asked.value)
        await connection.close()
    }
}
