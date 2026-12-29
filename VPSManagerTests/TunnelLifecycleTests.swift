import AppKit
import XCTest
@testable import VPSManager

/// Ownership of the listener and the connection in `TunnelEngine` across generations (F01, F13).
final class TunnelLifecycleTests: XCTestCase {
    /// A port the kernel just handed out on loopback; the probe socket is closed before returning.
    private func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let status = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { raw in
                Darwin.bind(fd, raw, length) == 0 ? getsockname(fd, raw, &length) : -1
            }
        }
        guard status == 0 else { throw POSIXError(.EIO) }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    /// `start` after `stop`: the old teardown runs late and must not take the new listener away.
    func testLateTeardownOfOldGenerationKeepsNewListener() async throws {
        let engine = TunnelEngine()
        let port = try freePort()
        engine.activate(generation: 1)
        try await engine.listen(port: port, generation: 1)
        XCTAssertTrue(engine.isListening)

        engine.retire(generation: 1)      // teardown, synchronous part
        engine.activate(generation: 2)    // start of the next generation
        await engine.stopListening(generation: 1) // teardown, late asynchronous part
        XCTAssertFalse(engine.isListening, "the old listener is closed")

        try await engine.listen(port: port, generation: 2)
        XCTAssertTrue(engine.isListening, "the new generation owns a listener")
        await engine.stopListening(generation: 1)
        XCTAssertTrue(engine.isListening, "a repeated old teardown changes nothing")
        await engine.stopListening(generation: 2)
        XCTAssertFalse(engine.isListening)
    }

    /// A bind that completes after its generation was retired is an error, not a silent success.
    func testListenAfterRetireIsCancelled() async throws {
        let engine = TunnelEngine()
        let port = try freePort()
        engine.activate(generation: 1)
        engine.retire(generation: 1)
        do {
            try await engine.listen(port: port, generation: 1)
            XCTFail("listen succeeded for a retired generation")
        } catch is CancellationError {
        }
        XCTAssertFalse(engine.isListening)
    }

    /// `retire` is compare-and-clear: an older generation cannot retire a newer one.
    func testRetireOfOldGenerationDoesNotTouchNewOwner() async throws {
        let engine = TunnelEngine()
        let port = try freePort()
        engine.activate(generation: 2)
        engine.retire(generation: 1)
        try await engine.listen(port: port, generation: 2)
        XCTAssertTrue(engine.isListening)
        await engine.stopListening(generation: 2)
    }

    /// A late `listen` of a retired generation must not close the listener of the current one.
    func testLateListenOfOldGenerationKeepsNewListener() async throws {
        let engine = TunnelEngine()
        let port = try freePort()
        engine.activate(generation: 2)
        try await engine.listen(port: port, generation: 2)
        do {
            try await engine.listen(port: port, generation: 1)
            XCTFail("listen succeeded for an old generation")
        } catch is CancellationError {
        }
        XCTAssertTrue(engine.isListening, "the current listener survives")
        await engine.stopListening(generation: 2)
    }

    // MARK: TunnelService against a local sshd

    @MainActor
    private func waitFor(_ what: String, timeout: TimeInterval = 15, _ condition: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("timed out waiting for \(what)")
    }

    /// The first bytes sshd sends through the forwarded port prove that traffic crosses the tunnel.
    private nonisolated static func banner(port: Int) async -> String {
        await Task.detached { () -> String in
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return "" }
            defer { close(fd) }
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = UInt16(port).bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let connected = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else { return "" }
            var buffer = [UInt8](repeating: 0, count: 64)
            let count = read(fd, &buffer, buffer.count)
            return count > 0 ? String(decoding: buffer[..<count], as: UTF8.self) : ""
        }.value
    }

    @MainActor
    private func makeService(_ sshd: LocalSSHD) throws -> (TunnelService, ServerConfig) {
        try XCTSkipIf(FileManager.default.fileExists(atPath: TunnelAgentPaths.plist.path(percentEncoded: false)),
                      "a real LaunchAgent is installed on this Mac")
        let pool = SSHConnectionPool(keyProvider: { _ in KeyMaterial(pem: TestKeys.ed25519PEM) })
        let server = ServerConfig(
            id: UUID(), name: "local", host: "127.0.0.1", port: sshd.port, username: NSUserName(),
            keyID: UUID(), hostKey: try sshd.hostKeyLine, monitoringEnabled: false, monitoringInterval: 10
        )
        return (TunnelService(pool: pool, managesAgent: false), server)
    }

    @MainActor
    func testServiceChangesPortAndForwardsTraffic() async throws {
        let sshd = try LocalSSHD(authorizedKeys: [TestKeys.ed25519Line])
        defer { sshd.stop() }
        let (service, server) = try makeService(sshd)
        defer { service.stop() }
        let chain = UUID()
        let first = try freePort()
        service.start(chainID: chain, ingress: server, localPort: first, remotePort: sshd.port)
        try await waitFor("tunnel up: \(service.state)") { service.state.isUp }
        let before = await Self.banner(port: first)
        XCTAssertTrue(before.hasPrefix("SSH-"), before)

        let second = try freePort()
        service.start(chainID: chain, ingress: server, localPort: second, remotePort: sshd.port)
        try await waitFor("tunnel up on the new port") { service.state.isUp }
        let after = await Self.banner(port: second)
        XCTAssertTrue(after.hasPrefix("SSH-"), after)
        let oldListening = await TunnelProbe.isListening(port: first)
        XCTAssertFalse(oldListening, "the old port is released")

        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await Task.sleep(for: .milliseconds(500))
        try await waitFor("tunnel up after wake") { service.state.isUp }
        let woken = await Self.banner(port: second)
        XCTAssertTrue(woken.hasPrefix("SSH-"), woken)
    }

    @MainActor
    func testTwentyRapidTogglesLeaveOneWorkingListener() async throws {
        let sshd = try LocalSSHD(authorizedKeys: [TestKeys.ed25519Line])
        defer { sshd.stop() }
        let (service, server) = try makeService(sshd)
        defer { service.stop() }
        let chain = UUID()
        let port = try freePort()
        for index in 0..<20 {
            service.start(chainID: chain, ingress: server, localPort: port, remotePort: sshd.port)
            try await Task.sleep(for: .milliseconds(index * 10))
            service.stop()
        }
        try await waitFor("port released") { !(await TunnelProbe.isListening(port: port)) }
        XCTAssertEqual(service.state, .stopped)

        service.start(chainID: chain, ingress: server, localPort: port, remotePort: sshd.port)
        try await waitFor("tunnel up after toggles") { service.state.isUp }
        let text = await Self.banner(port: port)
        XCTAssertTrue(text.hasPrefix("SSH-"), "\(text) \(service.state)")
        service.stop()
        try await waitFor("port released at the end") { !(await TunnelProbe.isListening(port: port)) }
    }
}
