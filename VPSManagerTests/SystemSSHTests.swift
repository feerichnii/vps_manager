import CryptoKit
import Darwin
import XCTest
@testable import VPSManager

final class KnownHostsFileTests: XCTestCase {
    private let keyA = KeyMaterial.generateEd25519(comment: "a")
    private let keyB = KeyMaterial.generateEd25519(comment: "b")

    private func line(_ hosts: String, _ key: KeyMaterial, marker: String? = nil) throws -> String {
        let info = try key.publicInfo
        return [marker, hosts, info.type, info.base64].compactMap { $0 }.joined(separator: " ")
    }

    /// Same format as `ssh-keygen -H`: `|1|salt|HMAC-SHA1(salt, name)`.
    private func hashed(_ name: String) -> String {
        let salt = Data((0..<20).map { UInt8($0 + 1) })
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: Data(name.utf8), using: SymmetricKey(data: salt))
        return "|1|\(salt.base64EncodedString())|\(Data(mac).base64EncodedString())"
    }

    func testPlainHostAndNonDefaultPort() throws {
        let file = KnownHostsFile(contents: """
        # comment
        example.com,192.0.2.10 \(try line("", keyA).dropFirst())
        [example.com]:2222 \(try line("", keyB).dropFirst())
        """)
        let blobA = try keyA.publicInfo.blob
        let blobB = try keyB.publicInfo.blob
        XCTAssertEqual(file.match(host: "example.com", port: 22).keys.map(\.blob), [blobA])
        XCTAssertEqual(file.match(host: "192.0.2.10", port: 22).keys.map(\.blob), [blobA])
        XCTAssertEqual(file.match(host: "EXAMPLE.com", port: 22).keys.map(\.blob), [blobA])
        // A bare name only matches port 22, as in OpenSSH.
        XCTAssertEqual(file.match(host: "example.com", port: 2222).keys.map(\.blob), [blobB])
        XCTAssertTrue(file.match(host: "example.com", port: 2200).keys.isEmpty)
        XCTAssertTrue(file.match(host: "other.org", port: 22).keys.isEmpty)
    }

    func testHashedHosts() throws {
        let file = KnownHostsFile(contents: try """
        \(line(hashed("vps.example.org"), keyA))
        \(line(hashed("[vps.example.org]:2222"), keyB))
        """)
        XCTAssertEqual(file.entries.count, 2)
        XCTAssertTrue(file.entries[0].isHashed)
        XCTAssertEqual(file.match(host: "vps.example.org", port: 22).keys.map(\.blob), [try keyA.publicInfo.blob])
        XCTAssertEqual(file.match(host: "vps.example.org", port: 2222).keys.map(\.blob), [try keyB.publicInfo.blob])
        XCTAssertTrue(file.match(host: "nope.example.org", port: 22).keys.isEmpty)
    }

    func testWildcardsNegationAndRevoked() throws {
        let file = KnownHostsFile(contents: try """
        *.corp.example,!secret.corp.example \(line("", keyA).dropFirst())
        @revoked bad.example \(line("", keyB).dropFirst())
        @cert-authority *.ca.example \(line("", keyA).dropFirst())
        """)
        XCTAssertEqual(file.match(host: "web.corp.example", port: 22).keys.count, 1)
        XCTAssertTrue(file.match(host: "secret.corp.example", port: 22).keys.isEmpty)
        let bad = file.match(host: "bad.example", port: 22)
        XCTAssertTrue(bad.keys.isEmpty)
        XCTAssertEqual(bad.revoked.count, 1)
        XCTAssertEqual(file.entries.count, 2, "cert-authority lines are not host keys")
    }

    func testWildcardMatcher() {
        XCTAssertTrue(KnownHostsFile.wildcardMatch("*", "anything"))
        XCTAssertTrue(KnownHostsFile.wildcardMatch("10.0.?.*", "10.0.1.55"))
        XCTAssertFalse(KnownHostsFile.wildcardMatch("10.0.?.*", "10.0.12.5"))
        XCTAssertTrue(KnownHostsFile.wildcardMatch("a*b*c", "aXXbYYc"))
        XCTAssertFalse(KnownHostsFile.wildcardMatch("a*b", "abc"))
    }

    func testGarbageLinesAreIgnored() {
        let file = KnownHostsFile(contents: "not a valid line\nhost ssh-ed25519 !!!notbase64!!!\n\n")
        XCTAssertTrue(file.entries.isEmpty)
    }
}

final class SSHConfigParserTests: XCTestCase {
    func testParsesHostsAndDefaults() {
        let hosts = SSHConfigParser.parse("""
        # my servers
        Host web db
            HostName 203.0.113.5
            User deploy
            Port 2200
            IdentityFile ~/.ssh/web_key

        Host jump
            HostName=jump.example.org

        Host *.internal
            User ignored

        Match host foo
            User nobody

        Host *
            User fallback
            IdentityFile ~/.ssh/default
        """)
        XCTAssertEqual(hosts.map(\.alias), ["web", "db", "jump"])
        let web = hosts[0]
        XCTAssertEqual(web.address, "203.0.113.5")
        XCTAssertEqual(web.user, "deploy")
        XCTAssertEqual(web.port, 2200)
        XCTAssertEqual(web.identityFiles, ["~/.ssh/web_key"])
        let jump = hosts[2]
        XCTAssertEqual(jump.address, "jump.example.org")
        XCTAssertEqual(jump.user, "fallback")
        XCTAssertEqual(jump.identityFiles, ["~/.ssh/default"])
    }

    func testAliasWithoutHostNameIsItsOwnAddress() {
        let hosts = SSHConfigParser.parse("Host box.example.org\n  User me\n")
        XCTAssertEqual(hosts.first?.address, "box.example.org")
    }

    func testIdentityFileExpansion() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        XCTAssertEqual(SSHConfigParser.expand(identityFile: "~/.ssh/k").path, home + "/.ssh/k")
        XCTAssertEqual(SSHConfigParser.expand(identityFile: "/tmp/k").path, "/tmp/k")
        XCTAssertEqual(SSHConfigParser.expand(identityFile: "k").path, home + "/.ssh/k")
    }
}

final class SystemKeyScannerTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vpsm-scan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    func testFindsKeysAndSkipsEverythingElse() throws {
        let material = KeyMaterial.generateEd25519(comment: "me@laptop")
        try material.pem.write(to: dir.appendingPathComponent("id_ed25519"), atomically: true, encoding: .utf8)
        let info = try material.publicInfo
        try (info.authorizedKeysLine(comment: "me@laptop") + "\n")
            .write(to: dir.appendingPathComponent("id_ed25519.pub"), atomically: true, encoding: .utf8)
        try "Host x\n".write(to: dir.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        try "x ssh-ed25519 AAAA\n".write(to: dir.appendingPathComponent("known_hosts"), atomically: true, encoding: .utf8)
        try "-----BEGIN RSA PRIVATE KEY-----\nabc\n-----END RSA PRIVATE KEY-----\n"
            .write(to: dir.appendingPathComponent("old_rsa"), atomically: true, encoding: .utf8)

        let keys = SystemKeyScanner.scan(directory: dir)
        XCTAssertEqual(keys.map(\.fileName), ["id_ed25519", "old_rsa"])

        let ed = keys[0]
        XCTAssertEqual(ed.type, "ssh-ed25519")
        XCTAssertEqual(ed.fingerprint, info.fingerprint)
        XCTAssertEqual(ed.comment, "me@laptop")
        XCTAssertEqual(ed.isEncrypted, false)
        XCTAssertTrue(ed.isImportable)

        let legacy = keys[1]
        XCTAssertFalse(legacy.isImportable)
        XCTAssertNil(legacy.fingerprint)
    }

    func testMissingDirectoryGivesNoKeys() {
        XCTAssertTrue(SystemKeyScanner.scan(directory: dir.appendingPathComponent("nope")).isEmpty)
    }
}

/// A tiny fake ssh-agent on a Unix socket that answers `REQUEST_IDENTITIES`.
final class SSHAgentClientTests: XCTestCase {
    private var socketPath: String!
    private var listener: Int32 = -1

    override func setUp() {
        socketPath = "/tmp/vpsm-agent-\(getpid())-\(UInt32.random(in: 0...99999)).sock"
    }

    override func tearDown() {
        if listener >= 0 { close(listener) }
        unlink(socketPath)
    }

    private func startAgent(response: Data) throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { dest in
                _ = socketPath.withCString { strncpy(dest, $0, capacity - 1) }
            }
        }
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try XCTSkipIf(bound != 0, "cannot bind a Unix socket here")
        Darwin.listen(listener, 1)
        let fd = listener
        Thread.detachNewThread {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            var request = [UInt8](repeating: 0, count: 5)
            _ = read(client, &request, 5)
            XCTAssertEqual(request, [0, 0, 0, 1, 11], "client must only ask for identities")
            _ = response.withUnsafeBytes { write(client, $0.baseAddress, response.count) }
            close(client)
        }
    }

    private func answer(_ keys: [(OpenSSHPublicInfo, String)]) -> Data {
        var body = SSHWireWriter()
        body.writeUInt32(UInt32(keys.count))
        for (info, comment) in keys {
            body.writeString(info.blob)
            body.writeString(comment)
        }
        var payload = Data([12])
        payload.append(body.data)
        var message = SSHWireWriter()
        message.writeUInt32(UInt32(payload.count))
        var data = message.data
        data.append(payload)
        return data
    }

    func testListsIdentities() throws {
        let a = try KeyMaterial.generateEd25519(comment: "a").publicInfo
        let b = try KeyMaterial.generateEd25519(comment: "b").publicInfo
        try startAgent(response: answer([(a, "work laptop"), (b, "")]))

        let identities = try SSHAgentClient.listIdentities(socketPath: socketPath)
        XCTAssertEqual(identities.map(\.fingerprint), [a.fingerprint, b.fingerprint])
        XCTAssertEqual(identities.first?.comment, "work laptop")
        XCTAssertEqual(identities.first?.typeLabel, "ed25519")
    }

    func testEmptyAgent() throws {
        try startAgent(response: answer([]))
        XCTAssertTrue(try SSHAgentClient.listIdentities(socketPath: socketPath).isEmpty)
    }

    func testFailureReplyIsAnError() throws {
        try startAgent(response: Data([0, 0, 0, 1, 5]))
        XCTAssertThrowsError(try SSHAgentClient.listIdentities(socketPath: socketPath))
    }

    func testMissingSocketIsAnError() {
        XCTAssertThrowsError(try SSHAgentClient.listIdentities(socketPath: "/tmp/vpsm-no-such-agent.sock"))
    }
}

/// `known_hosts` plugged into the real host key check, against a throwaway sshd.
final class KnownHostsVerificationTests: XCTestCase {
    private var sshd: LocalSSHD!

    override func setUpWithError() throws {
        sshd = try LocalSSHD(authorizedKeys: [TestKeys.ed25519Line])
    }

    override func tearDown() {
        sshd?.stop()
    }

    private func connect(prompter: HostKeyPrompter?, knownHosts: KnownHostsLookup?) async throws -> SSHConnection {
        try await SSHConnection.connect(
            host: "127.0.0.1",
            port: sshd.port,
            username: NSUserName(),
            auth: .key(KeyMaterial(pem: TestKeys.ed25519PEM)),
            pinnedHostKey: nil,
            prompter: prompter,
            knownHosts: knownHosts
        )
    }

    func testMatchingKnownHostSkipsPrompt() async throws {
        let key = try OpenSSHPublicInfo(authorizedKeysLine: try sshd.hostKeyLine)
        let lookup: KnownHostsLookup = { _, _ in KnownHostsMatch(keys: [key]) }
        let asked = Box<Bool>(false)
        let connection = try await connect(prompter: { _ in asked.value = true; return false }, knownHosts: lookup)
        defer { Task { await connection.close() } }
        XCTAssertFalse(asked.value)
        XCTAssertNotNil(connection.acceptedHostKey, "the key must be pinned for later connections")
    }

    func testDifferentKnownKeyShowsWarning() async throws {
        let other = try KeyMaterial.generateEd25519(comment: "other").publicInfo
        let lookup: KnownHostsLookup = { _, _ in KnownHostsMatch(keys: [other]) }
        let seen = Box<HostKeyChallenge?>(nil)
        let connection = try await connect(prompter: { challenge in seen.value = challenge; return true }, knownHosts: lookup)
        defer { Task { await connection.close() } }
        let warning = try XCTUnwrap(seen.value?.warning)
        XCTAssertTrue(warning.contains(other.fingerprint))
    }

    func testRevokedKeyIsRefusedWithoutPrompt() async throws {
        let key = try OpenSSHPublicInfo(authorizedKeysLine: try sshd.hostKeyLine)
        let lookup: KnownHostsLookup = { _, _ in KnownHostsMatch(revoked: [key]) }
        let asked = Box<Bool>(false)
        do {
            _ = try await connect(prompter: { _ in asked.value = true; return true }, knownHosts: lookup)
            XCTFail("expected refusal")
        } catch let error as SSHError {
            XCTAssertEqual(error, .hostKeyRejected)
        }
        XCTAssertFalse(asked.value)
    }

    func testUnknownHostStillPrompts() async throws {
        let lookup: KnownHostsLookup = { _, _ in KnownHostsMatch() }
        let seen = Box<HostKeyChallenge?>(nil)
        let connection = try await connect(prompter: { challenge in seen.value = challenge; return true }, knownHosts: lookup)
        defer { Task { await connection.close() } }
        XCTAssertNotNil(seen.value)
        XCTAssertNil(seen.value?.warning)
    }
}
