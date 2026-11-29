import XCTest
@testable import VPSManager

final class ProvisioningTests: XCTestCase {
    private var home: URL!
    private var sshd: LocalSSHD!
    private let user = NSUserName()

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("vpsm-prov-\(UUID().uuidString)")
        // The "first login" key stands in for the password, and lives in the same file the app will append to.
        sshd = try LocalSSHD(
            authorizedKeys: [TestKeys.ed25519Line],
            authorizedKeysFile: home.appendingPathComponent(".ssh/authorized_keys")
        )
    }

    override func tearDown() {
        sshd?.stop()
        if let home { try? FileManager.default.removeItem(at: home) }
    }

    func testProvisionInstallsKeyAndVerifiesLogin() async throws {
        let newKey = KeyMaterial.generateEd25519(comment: "vpsmanager-new")
        let line = try newKey.publicInfo.authorizedKeysLine(comment: "vpsmanager-new")
        let steps = Box<[ServerProvisioner.Step]>([])
        let challenge = Box<HostKeyChallenge?>(nil)

        var provisioner = ServerProvisioner()
        provisioner.commandPrefix = "HOME=\(shellQuote(home.path)) "
        let output = try await provisioner.provision(
            .init(
                host: "127.0.0.1",
                port: sshd.port,
                username: user,
                initialAuth: .key(KeyMaterial(pem: TestKeys.ed25519PEM)),
                keyMaterial: newKey,
                publicKeyLine: line
            ),
            prompter: { c in
                challenge.value = c
                return true
            },
            progress: { step in steps.value.append(step) }
        )

        XCTAssertEqual(steps.value, [.connecting, .installingKey, .verifyingKey])
        XCTAssertFalse(output.keyWasAlreadyInstalled)
        XCTAssertEqual(challenge.value?.keyLine, output.hostKey)
        let hostKey = try OpenSSHPublicInfo(authorizedKeysLine: output.hostKey)
        let expected = try OpenSSHPublicInfo(authorizedKeysLine: try sshd.hostKeyLine)
        XCTAssertEqual(hostKey.blob, expected.blob)

        let content = try String(contentsOf: home.appendingPathComponent(".ssh/authorized_keys"), encoding: .utf8)
        XCTAssertTrue(content.contains(TestKeys.ed25519Line))
        XCTAssertTrue(content.contains(line))

        // Second run is idempotent.
        let again = try await provisioner.provision(
            .init(
                host: "127.0.0.1", port: sshd.port, username: user,
                initialAuth: .key(KeyMaterial(pem: TestKeys.ed25519PEM)),
                keyMaterial: newKey, publicKeyLine: line
            ),
            prompter: { _ in true },
            progress: { _ in }
        )
        XCTAssertTrue(again.keyWasAlreadyInstalled)
    }

    func testProvisionFailsWhenHostKeyRejectedAndInstallsNothing() async throws {
        let newKey = KeyMaterial.generateEd25519(comment: "x")
        var provisioner = ServerProvisioner()
        provisioner.commandPrefix = "HOME=\(shellQuote(home.path)) "
        do {
            _ = try await provisioner.provision(
                .init(
                    host: "127.0.0.1", port: sshd.port, username: user,
                    initialAuth: .key(KeyMaterial(pem: TestKeys.ed25519PEM)),
                    keyMaterial: newKey,
                    publicKeyLine: try newKey.publicInfo.authorizedKeysLine()
                ),
                prompter: { _ in false },
                progress: { _ in }
            )
            XCTFail("expected rejection")
        } catch let error as SSHError {
            XCTAssertEqual(error, .hostKeyRejected)
        }
        let content = try String(contentsOf: home.appendingPathComponent(".ssh/authorized_keys"), encoding: .utf8)
        XCTAssertEqual(content, TestKeys.ed25519Line + "\n")
    }

    func testHardeningScriptIsValidShell() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("harden-\(UUID().uuidString).sh")
        try PasswordAuthHardening.scriptBody().write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-n", file.path]
        let pipe = Pipe()
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let err = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, err)

        // The wrapped one-liner must survive quoting too.
        let wrapped = PasswordAuthHardening.script()
        XCTAssertTrue(wrapped.hasPrefix("sh -c '"))
    }
}
