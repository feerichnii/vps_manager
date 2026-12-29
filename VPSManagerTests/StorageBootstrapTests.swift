import SQLite3
import SwiftData
import XCTest
@testable import VPSManager

/// T03: the store moves from the shared `default.store` to its own file without ever losing or overwriting data.
@MainActor
final class StorageBootstrapTests: XCTestCase {
    private var root: URL!
    private var locations: StorageBootstrap.Locations!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("vpsm-storage-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        locations = .init(
            store: root.appendingPathComponent("VPSManager/VPSManager.store"),
            legacy: root.appendingPathComponent("default.store")
        )
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: root)
    }

    private var bootstrap: StorageBootstrap { StorageBootstrap(locations: locations) }

    private struct Fixture {
        var container: ModelContainer
        var serverID: UUID
        var keyID: UUID
    }

    /// A store written by the previous version: 2 servers, 1 key (referenced by a server), 1 chain with 2 nodes.
    /// The container stays open, so part of the data is still in the WAL like on a live system.
    private func makeLegacyStore() throws -> Fixture {
        let schema = AppSchema.current
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: locations.legacy))
        let context = container.mainContext
        let key = SSHKeyRecord(name: "main", type: "ssh-ed25519", publicKey: "ssh-ed25519 AAAA test", fingerprint: "SHA256:test")
        let server = Server(name: "in", host: "192.0.2.1", username: "root", keyID: key.id)
        let egress = Server(name: "out", host: "192.0.2.2", username: "root", keyID: key.id)
        let chain = Chain(name: "main")
        context.insert(key)
        context.insert(server)
        context.insert(egress)
        context.insert(chain)
        context.insert(ChainNode(chainID: chain.id, serverID: server.id, role: .ingress))
        context.insert(ChainNode(chainID: chain.id, serverID: egress.id, role: .egress, linkName: "egress-1"))
        try context.save()
        return Fixture(container: container, serverID: server.id, keyID: key.id)
    }

    private func digest(_ url: URL) throws -> [String: Data] {
        var files: [String: Data] = [:]
        for suffix in ["", "-wal", "-shm"] {
            let path = url.path + suffix
            if fm.fileExists(atPath: path) { files[suffix] = try Data(contentsOf: URL(fileURLWithPath: path)) }
        }
        return files
    }

    private func openMigrated() throws -> ModelContext {
        let schema = AppSchema.current
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: locations.store))
        return ModelContext(container)
    }

    private var leftovers: [String] {
        ((try? fm.contentsOfDirectory(atPath: locations.directory.path)) ?? []).filter { $0.contains(".migrating") }
    }

    func testFreshInstallCreatesNothingButTheDirectory() {
        XCTAssertEqual(bootstrap.prepare(), .fresh)
        XCTAssertTrue(fm.fileExists(atPath: locations.directory.path))
        XCTAssertFalse(fm.fileExists(atPath: locations.store.path))
        XCTAssertFalse(fm.fileExists(atPath: locations.legacy.path))
    }

    func testLegacyStoreIsMigratedWithMatchingCountsAndLeftInPlace() throws {
        let fixture = try makeLegacyStore()
        let outcome = bootstrap.prepare()
        XCTAssertEqual(outcome, .migrated(.init(servers: 2, keys: 1, chains: 1, nodes: 2)))

        let context = try openMigrated()
        let servers = try context.fetch(FetchDescriptor<Server>())
        XCTAssertEqual(servers.count, 2)
        XCTAssertEqual(servers.first { $0.id == fixture.serverID }?.keyID, fixture.keyID, "key references survive")
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ChainNode>()), 2)

        XCTAssertTrue(fm.fileExists(atPath: locations.legacy.path), "the source is never deleted")
        XCTAssertEqual(try fixture.container.mainContext.fetchCount(FetchDescriptor<Server>()), 2)
        let marker = try JSONDecoder.iso.decode(StorageBootstrap.Marker.self, from: Data(contentsOf: locations.marker))
        XCTAssertEqual(marker.source, locations.legacy.path)
        XCTAssertEqual(marker.counts.servers, 2)
        XCTAssertTrue(leftovers.isEmpty, "\(leftovers)")
    }

    func testSecondRunChangesNothing() throws {
        let fixture = try makeLegacyStore()
        XCTAssertEqual(bootstrap.prepare(), .migrated(.init(servers: 2, keys: 1, chains: 1, nodes: 2)))
        let store = try digest(locations.store)
        let marker = try Data(contentsOf: locations.marker)

        // New data in the old store after the move must not be merged in again or overwrite anything.
        fixture.container.mainContext.insert(Server(name: "late", host: "192.0.2.9", username: "root"))
        try fixture.container.mainContext.save()

        XCTAssertEqual(bootstrap.prepare(), .existing)
        XCTAssertEqual(try digest(locations.store), store)
        XCTAssertEqual(try Data(contentsOf: locations.marker), marker)
    }

    func testForeignDefaultStoreIsLeftAlone() throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(locations.legacy.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE ZNOTE (Z_PK INTEGER PRIMARY KEY, ZTEXT VARCHAR); INSERT INTO ZNOTE VALUES (1, 'x');", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let before = try digest(locations.legacy)

        XCTAssertEqual(bootstrap.prepare(), .skippedForeign)
        XCTAssertEqual(try digest(locations.legacy), before)
        XCTAssertFalse(fm.fileExists(atPath: locations.store.path))
        XCTAssertFalse(fm.fileExists(atPath: locations.marker.path))
    }

    func testInterruptedMigrationIsCleanedUpAndRetried() throws {
        let fixture = try makeLegacyStore()
        // Closing the container checkpoints its WAL; that must not race with the migration reading the store.
        defer { withExtendedLifetime(fixture) {} }
        try fm.createDirectory(at: locations.directory, withIntermediateDirectories: true)
        // A crash mid-copy: half a temp file and a stray WAL, no final store.
        try Data(repeating: 0xAB, count: 1024).write(to: locations.temporary)
        try Data(repeating: 0xCD, count: 64).write(to: URL(fileURLWithPath: locations.temporary.path + "-wal"))

        XCTAssertEqual(bootstrap.prepare(), .migrated(.init(servers: 2, keys: 1, chains: 1, nodes: 2)))
        XCTAssertTrue(leftovers.isEmpty, "\(leftovers)")
        XCTAssertEqual(try openMigrated().fetchCount(FetchDescriptor<Server>()), 2)
    }

    func testCorruptLegacyStoreFailsWithoutCreatingAnEmptyStore() throws {
        let garbage = Data(String(repeating: "definitely not sqlite ", count: 300).utf8)
        try garbage.write(to: locations.legacy)

        guard case .failed(let reason) = bootstrap.prepare() else { return XCTFail("a corrupt store must not be skipped") }
        XCTAssertTrue(reason.contains("не изменена"), reason)
        XCTAssertFalse(fm.fileExists(atPath: locations.store.path), "no empty store over the user's data")
        XCTAssertEqual(try Data(contentsOf: locations.legacy), garbage)
        XCTAssertFalse(StorageBootstrap.Outcome.failed(reason).canOpenStore)
    }

    func testOutOfSpaceFailsCleanlyAndRetrySucceeds() throws {
        let fixture = try makeLegacyStore()
        let before = try digest(locations.legacy)
        var full = bootstrap
        full.snapshot = { _, destination in
            try Data(repeating: 0, count: 4096).write(to: destination)
            throw POSIXError(.ENOSPC)
        }

        guard case .failed(let reason) = full.prepare() else { return XCTFail("expected a failure") }
        XCTAssertTrue(reason.contains("Недостаточно места"), reason)
        XCTAssertFalse(fm.fileExists(atPath: locations.store.path))
        XCTAssertTrue(leftovers.isEmpty, "the partial copy is removed")
        XCTAssertEqual(try digest(locations.legacy)[""], before[""], "the source is not modified")

        XCTAssertEqual(bootstrap.prepare(), .migrated(.init(servers: 2, keys: 1, chains: 1, nodes: 2)), "«Повторить» works")
        _ = fixture
    }

    func testCountMismatchIsAFailure() throws {
        let fixture = try makeLegacyStore()
        // Closing the container checkpoints its WAL; that must not race with the migration reading the store.
        defer { withExtendedLifetime(fixture) {} }
        var lossy = bootstrap
        // A "copy" that silently lost data: an empty store with the right tables.
        lossy.snapshot = { _, destination in
            let schema = AppSchema.current
            _ = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: destination))
        }
        guard case .failed(let reason) = lossy.prepare() else { return XCTFail("expected a failure") }
        XCTAssertTrue(reason.contains("не сошёлся"), reason)
        XCTAssertFalse(fm.fileExists(atPath: locations.store.path))
        XCTAssertTrue(leftovers.isEmpty, "\(leftovers)")
    }

    func testImportBackupMovesTheBrokenStoreAside() throws {
        let fixture = try makeLegacyStore()
        // Closing the container checkpoints its WAL; that must not race with the migration reading the store.
        defer { withExtendedLifetime(fixture) {} }
        try fm.createDirectory(at: locations.directory, withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: locations.store)

        XCTAssertEqual(bootstrap.importBackup(from: locations.legacy), .migrated(.init(servers: 2, keys: 1, chains: 1, nodes: 2)))
        let names = try fm.contentsOfDirectory(atPath: locations.directory.path)
        XCTAssertTrue(names.contains { $0.hasPrefix("VPSManager.store.broken-") }, "\(names)")
        XCTAssertEqual(try openMigrated().fetchCount(FetchDescriptor<Server>()), 2)
    }

    func testImportBackupRejectsCurrentStorePath() throws {
        let fixture = try makeLegacyStore()
        defer { withExtendedLifetime(fixture) {} }
        XCTAssertEqual(bootstrap.prepare(), .migrated(.init(servers: 2, keys: 1, chains: 1, nodes: 2)))
        let before = try digest(locations.store)

        guard case .failed(let reason) = bootstrap.importBackup(from: locations.store) else {
            return XCTFail("current active store must be rejected")
        }
        XCTAssertTrue(reason.contains("текущий файл"), reason)
        XCTAssertEqual(try digest(locations.store), before)
        let names = try fm.contentsOfDirectory(atPath: locations.directory.path)
        XCTAssertFalse(names.contains { $0.hasPrefix("VPSManager.store.broken-") }, "\(names)")
    }

    func testImportBackupValidatesSourceBeforeReplacingExistingStore() throws {
        let fixture = try makeLegacyStore()
        defer { withExtendedLifetime(fixture) {} }
        XCTAssertEqual(bootstrap.prepare(), .migrated(.init(servers: 2, keys: 1, chains: 1, nodes: 2)))
        let before = try digest(locations.store)

        let foreign = root.appendingPathComponent("foreign.store")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(foreign.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE ZNOTE (Z_PK INTEGER PRIMARY KEY, ZTEXT VARCHAR); INSERT INTO ZNOTE VALUES (1, 'x');", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        guard case .failed(let reason) = bootstrap.importBackup(from: foreign) else {
            return XCTFail("foreign backup must fail")
        }
        XCTAssertTrue(reason.contains("не похож на базу"), reason)
        XCTAssertEqual(try digest(locations.store), before)
        let names = try fm.contentsOfDirectory(atPath: locations.directory.path)
        XCTAssertFalse(names.contains { $0.hasPrefix("VPSManager.store.broken-") }, "\(names)")
    }
}

private extension JSONDecoder {
    static var iso: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
