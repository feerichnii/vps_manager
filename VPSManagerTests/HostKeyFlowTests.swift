import XCTest
@testable import VPSManager

@MainActor
final class HostKeyPromptCenterTests: XCTestCase {
    private let challenge = HostKeyChallenge(
        host: "example.org", port: 22, keyLine: "ssh-ed25519 AAAA", keyType: "ssh-ed25519", fingerprint: "SHA256:abc"
    )

    func testUnansweredPromptTimesOutAsRejected() async {
        let center = HostKeyPromptCenter()
        let started = Date()
        let accepted = await center.prompt(challenge, timeout: .milliseconds(100))
        XCTAssertFalse(accepted)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertTrue(center.queue.isEmpty, "an expired question must leave the queue")
    }

    func testIdenticalChallengesShareOneQuestionAndOneAnswer() async {
        let center = HostKeyPromptCenter()
        let challenge = self.challenge
        async let first = center.prompt(challenge)
        async let second = center.prompt(challenge)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(center.queue.count, 1)
        center.resolve(true)
        let results = await [first, second]
        XCTAssertEqual(results, [true, true])
        XCTAssertTrue(center.queue.isEmpty)
    }

    func testDifferentFingerprintsAreSeparateQuestions() async {
        let center = HostKeyPromptCenter()
        let challenge = self.challenge
        let other = HostKeyChallenge(host: challenge.host, port: 22, keyLine: "x", keyType: "t", fingerprint: "SHA256:other")
        async let first = center.prompt(challenge)
        async let second = center.prompt(other)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(center.queue.count, 2)
        center.resolve(true)
        center.resolve(false)
        let results = await [first, second]
        XCTAssertEqual(results, [true, false])
    }

    func testAttentionCallbackFiresOncePerQuestion() async {
        let center = HostKeyPromptCenter()
        let challenge = self.challenge
        var calls = 0
        center.onNeedsAttention = { _ in calls += 1 }
        async let a = center.prompt(challenge)
        async let b = center.prompt(challenge)
        try? await Task.sleep(for: .milliseconds(100))
        center.resolve(false)
        _ = await [a, b]
        XCTAssertEqual(calls, 1)
    }
}

final class HostKeyPoolTests: XCTestCase {
    private var sshd: LocalSSHD!
    private let user = NSUserName()

    override func setUpWithError() throws {
        sshd = try LocalSSHD(authorizedKeys: [TestKeys.ed25519Line])
    }

    override func tearDown() {
        sshd?.stop()
    }

    private func server(hostKey: String? = nil) -> ServerConfig {
        ServerConfig(
            id: UUID(), name: "local", host: "127.0.0.1", port: sshd.port, username: user,
            keyID: UUID(), hostKey: hostKey, monitoringEnabled: false, monitoringInterval: 10
        )
    }

    private func pool(prompter: HostKeyPrompter?) -> SSHConnectionPool {
        SSHConnectionPool(keyProvider: { _ in KeyMaterial(pem: TestKeys.ed25519PEM) }, prompter: prompter)
    }

    func testRefusalIsRememberedUntilCleared() async throws {
        let asked = Box<Int>(0)
        let pool = pool(prompter: { _ in asked.value += 1; return false })
        let server = server()

        do { _ = try await pool.connection(for: server); XCTFail("expected refusal") }
        catch let error as SSHError { XCTAssertEqual(error, .hostKeyRejected) }
        XCTAssertEqual(asked.value, 1)

        for _ in 0..<3 {
            do { _ = try await pool.connection(for: server); XCTFail("expected remembered refusal") }
            catch let error as SSHError { XCTAssertEqual(error, .hostKeyRejectedEarlier) }
        }
        XCTAssertEqual(asked.value, 1, "a remembered refusal must not raise new prompts")
        let rejected = await pool.isHostKeyRejected(server.id)
        XCTAssertTrue(rejected)

        await pool.clearHostKeyRejection(server.id)
        do { _ = try await pool.connection(for: server) } catch {}
        XCTAssertEqual(asked.value, 2, "after clearing, the user is asked again")
    }

    func testBackgroundConnectionNeverAsksTheUser() async throws {
        let asked = Box<Int>(0)
        let pool = pool(prompter: { _ in asked.value += 1; return true })
        do {
            _ = try await pool.connection(for: server(), interactive: false)
            XCTFail("an unconfirmed key must not be accepted in the background")
        } catch let error as SSHError {
            XCTAssertEqual(error, .hostKeyUnverifiable)
            XCTAssertEqual(MonitoringService.hostKeyIssue(for: error), .notConfirmed)
        }
        XCTAssertEqual(asked.value, 0)
        let rejected = await pool.isHostKeyRejected(server().id)
        XCTAssertFalse(rejected)
    }

    func testBackgroundConnectionWorksOnceKeyIsPinned() async throws {
        let pool = pool(prompter: nil)
        let connection = try await pool.connection(for: server(hostKey: try sshd.hostKeyLine), interactive: false)
        XCTAssertTrue(connection.isConnected)
        await pool.disconnectAll()
    }

    func testInteractiveCallerAfterFailedBackgroundAttemptStillGetsAPrompt() async throws {
        let asked = Box<Int>(0)
        let pool = pool(prompter: { _ in asked.value += 1; return true })
        let server = server()
        _ = try? await pool.connection(for: server, interactive: false)
        let connection = try await pool.connection(for: server, interactive: true)
        XCTAssertEqual(asked.value, 1)
        XCTAssertTrue(connection.isConnected)
        await pool.disconnectAll()
    }

    @MainActor
    func testUnansweredPromptFailsConnectionWithinTimeout() async throws {
        let center = HostKeyPromptCenter()
        let pool = pool(prompter: { challenge in await center.prompt(challenge, timeout: .milliseconds(200)) })
        let started = Date()
        do {
            _ = try await pool.connection(for: server())
            XCTFail("expected failure")
        } catch let error as SSHError {
            XCTAssertEqual(error, .hostKeyRejected)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testForgetDuringConnectDiscardsTheStaleConnection() async throws {
        let learned = Box<Int>(0)
        let pool = SSHConnectionPool(
            keyProvider: { _ in KeyMaterial(pem: TestKeys.ed25519PEM) },
            prompter: { _ in
                try? await Task.sleep(for: .milliseconds(600)) // slow user
                return true
            },
            onHostKeyLearned: { _, _ in learned.value += 1 }
        )
        let server = server()

        let attempt = Task { try await pool.connection(for: server) }
        try await Task.sleep(for: .milliseconds(200))
        await pool.forget(server.id)

        do {
            _ = try await attempt.value
            XCTFail("a connection established before forget() must not be handed out")
        } catch {
            // expected: cancelled or discarded
        }
        let learnedKey = await pool.learnedHostKey(for: server.id)
        XCTAssertNil(learnedKey, "forget() must not be undone by the late attempt")
        XCTAssertEqual(learned.value, 0)

        // The pool is usable again and creates a fresh connection.
        let fresh = try await pool.connection(for: server)
        XCTAssertTrue(fresh.isConnected)
        await pool.disconnectAll()
    }
}
