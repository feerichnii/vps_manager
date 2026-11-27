import XCTest
@testable import VPSManager

/// Runs the generated scripts locally against a temporary $HOME.
final class AuthorizedKeysTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("vpsm-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    private func run(_ command: String) throws -> (out: String, status: Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return (String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines), process.terminationStatus)
    }

    private var authorizedKeysURL: URL { home.appendingPathComponent(".ssh/authorized_keys") }

    func testInstallIsIdempotentAndSetsPermissions() throws {
        let script = try AuthorizedKeys.installScript(publicKeyLine: TestKeys.ed25519Line)
        XCTAssertEqual(try run(script).out, "INSTALLED")
        XCTAssertEqual(try run(script).out, "EXISTS")

        let content = try String(contentsOf: authorizedKeysURL, encoding: .utf8)
        XCTAssertEqual(content, TestKeys.ed25519Line + "\n")

        let attrs = try FileManager.default.attributesOfItem(atPath: authorizedKeysURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? Int) ?? 0, 0o600)
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: home.appendingPathComponent(".ssh").path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? Int) ?? 0, 0o700)
    }

    func testInstallAddsNewlineWhenFileLacksOne() throws {
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        try "ssh-rsa AAAAexisting other".write(to: authorizedKeysURL, atomically: true, encoding: .utf8)
        _ = try run(try AuthorizedKeys.installScript(publicKeyLine: TestKeys.ed25519Line))
        let lines = try String(contentsOf: authorizedKeysURL, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(String(lines[0]), "ssh-rsa AAAAexisting other")
        XCTAssertEqual(String(lines[1]), TestKeys.ed25519Line)
    }

    func testRevokeRemovesOnlyThatKey() throws {
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        try "ssh-rsa AAAAexisting other\n".write(to: authorizedKeysURL, atomically: true, encoding: .utf8)
        _ = try run(try AuthorizedKeys.installScript(publicKeyLine: TestKeys.ed25519Line))

        XCTAssertEqual(try run(try AuthorizedKeys.checkScript(publicKeyLine: TestKeys.ed25519Line)).out, "PRESENT")
        XCTAssertEqual(try run(try AuthorizedKeys.revokeScript(publicKeyLine: TestKeys.ed25519Line)).out, "REVOKED")
        XCTAssertEqual(try run(try AuthorizedKeys.revokeScript(publicKeyLine: TestKeys.ed25519Line)).out, "ABSENT")
        XCTAssertEqual(try run(try AuthorizedKeys.checkScript(publicKeyLine: TestKeys.ed25519Line)).out, "ABSENT")

        let content = try String(contentsOf: authorizedKeysURL, encoding: .utf8)
        XCTAssertEqual(content, "ssh-rsa AAAAexisting other\n")
    }

    func testRevokeWithoutFile() throws {
        XCTAssertEqual(try run(try AuthorizedKeys.revokeScript(publicKeyLine: TestKeys.ed25519Line)).out, "ABSENT")
    }
}
