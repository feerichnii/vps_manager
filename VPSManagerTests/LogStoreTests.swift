import XCTest
@testable import VPSManager

final class LogStoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vpsm-logstore-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func server(name: String, id: UUID = UUID()) -> ServerConfig {
        ServerConfig(
            id: id, name: name, host: "h", port: 22, username: "u", keyID: nil, hostKey: nil,
            monitoringEnabled: false, monitoringInterval: 10
        )
    }

    func testDirectoryIsStableAcrossRename() throws {
        let store = LogStore(root: root)
        let id = UUID()
        let first = store.directory(for: server(name: "Prod EU", id: id))
        XCTAssertTrue(first.lastPathComponent.hasPrefix("Prod_EU-"))
        let renamed = store.directory(for: server(name: "Totally different", id: id))
        XCTAssertEqual(first.lastPathComponent, renamed.lastPathComponent)
        let other = store.directory(for: server(name: "Prod EU"))
        XCTAssertNotEqual(first.lastPathComponent, other.lastPathComponent)
    }

    func testListSortsNewestFirstAndSearchFindsLines() throws {
        let store = LogStore(root: root)
        let s = server(name: "S")
        let older = store.newLogURL(for: s, kind: .session, date: Date(timeIntervalSince1970: 1_700_000_000))
        let newer = store.newLogURL(for: s, kind: .command, date: Date(timeIntervalSince1970: 1_800_000_000))
        try "alpha\nNeedle here\nomega\n".write(to: older, atomically: true, encoding: .utf8)
        try "nothing\nanother needle\n".write(to: newer, atomically: true, encoding: .utf8)

        let files = store.list(for: s)
        XCTAssertEqual(files.map(\.kind), [.command, .session])

        let matches = store.search("needle", in: s)
        XCTAssertEqual(matches.count, 2)
        XCTAssertEqual(matches.first?.lineNumber, 2)
        XCTAssertTrue(store.search("   ", in: s).isEmpty)
    }

    func testNewLogURLAvoidsCollisions() throws {
        let store = LogStore(root: root)
        let s = server(name: "S")
        let date = Date()
        let a = store.newLogURL(for: s, kind: .session, date: date)
        try "x".write(to: a, atomically: true, encoding: .utf8)
        let b = store.newLogURL(for: s, kind: .session, date: date)
        XCTAssertNotEqual(a, b)
    }

    func testSessionLoggerWritesTimestampedCleanLines() throws {
        let store = LogStore(root: root)
        let url = store.newLogURL(for: server(name: "S"), kind: .session)
        let logger = SessionLogger(url: url, header: ["hdr"])
        logger.write(output: Data("\u{1b}[31mred\u{1b}[0m line\r\npartial".utf8))
        logger.close(reason: "test")
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("# hdr"))
        XCTAssertTrue(text.contains("] red line\n"))
        XCTAssertTrue(text.contains("] partial\n"))
        XCTAssertTrue(text.contains("# Сессия завершена"))
        XCTAssertFalse(text.contains("\u{1b}"))
    }
}
