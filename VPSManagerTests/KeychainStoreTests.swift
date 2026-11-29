import XCTest
@testable import VPSManager

final class MemoryBackend: KeychainBackend, @unchecked Sendable { // `items` is only accessed under `lock`
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    var failWrites = false

    init(_ items: [String: Data] = [:]) { self.items = items }

    func set(_ data: Data, account: String) throws {
        if failWrites { throw KeychainError.unexpectedStatus(-34018) }
        lock.withLock { items[account] = data }
    }

    func get(account: String) throws -> Data {
        guard let data = lock.withLock({ items[account] }) else { throw KeychainError.itemNotFound }
        return data
    }

    func delete(account: String) throws { lock.withLock { items[account] = nil } }
    func accounts() throws -> [String] { lock.withLock { items.keys.sorted() } }
}

final class KeychainStoreTests: XCTestCase {
    private func store(primary: MemoryBackend, legacy: MemoryBackend?) -> KeychainStore {
        KeychainStore(service: "test", primary: primary, legacy: legacy)
    }

    func testBackingChoiceRequiresTeamIDAndWorkingEntitlement() {
        XCTAssertEqual(KeychainStore.backing(hasTeamID: false, dataProtectionUsable: true), .legacy)
        XCTAssertEqual(KeychainStore.backing(hasTeamID: true, dataProtectionUsable: false), .legacy)
        XCTAssertEqual(KeychainStore.backing(hasTeamID: true, dataProtectionUsable: true), .dataProtection)
    }

    func testAdHocTestBuildStaysOnLegacyKeychain() {
        XCTAssertEqual(KeychainStore.currentBacking, .legacy, "unit tests run with an ad-hoc signature")
    }

    func testReadFallsBackToLegacyAndMigrates() throws {
        let legacy = MemoryBackend(["k": Data("secret".utf8)])
        let primary = MemoryBackend()
        let store = store(primary: primary, legacy: legacy)
        XCTAssertEqual(try store.get(account: "k"), Data("secret".utf8))
        XCTAssertEqual(try primary.get(account: "k"), Data("secret".utf8))
        XCTAssertThrowsError(try legacy.get(account: "k"), "the legacy copy is removed after a verified copy")
    }

    func testFailedMigrationKeepsTheLegacyItem() throws {
        let legacy = MemoryBackend(["k": Data("secret".utf8)])
        let primary = MemoryBackend()
        primary.failWrites = true
        let store = store(primary: primary, legacy: legacy)
        XCTAssertEqual(try store.get(account: "k"), Data("secret".utf8), "reading still works")
        XCTAssertEqual(try legacy.get(account: "k"), Data("secret".utf8), "nothing is lost")
        XCTAssertEqual(store.migrateLegacyItems(), 0)
    }

    func testMigrateAllMovesEverything() throws {
        let legacy = MemoryBackend(["a": Data("1".utf8), "b": Data("2".utf8)])
        let primary = MemoryBackend(["c": Data("3".utf8)])
        let store = store(primary: primary, legacy: legacy)
        XCTAssertEqual(store.migrateLegacyItems(), 2)
        XCTAssertEqual(try primary.accounts(), ["a", "b", "c"])
        XCTAssertEqual(try legacy.accounts(), [])
    }

    func testPrimaryValueWinsOverLegacyAndSetClearsStaleCopy() throws {
        let legacy = MemoryBackend(["k": Data("old".utf8)])
        let primary = MemoryBackend(["k": Data("new".utf8)])
        let store = store(primary: primary, legacy: legacy)
        XCTAssertEqual(try store.get(account: "k"), Data("new".utf8))
        try store.set(Data("newer".utf8), account: "k")
        XCTAssertThrowsError(try legacy.get(account: "k"))
        XCTAssertEqual(try store.get(account: "k"), Data("newer".utf8))
    }

    func testDeleteRemovesFromBothAndMissingItemThrows() throws {
        let legacy = MemoryBackend(["k": Data("x".utf8)])
        let primary = MemoryBackend(["k": Data("x".utf8)])
        let store = store(primary: primary, legacy: legacy)
        try store.delete(account: "k")
        XCTAssertThrowsError(try store.get(account: "k")) { error in
            guard case KeychainError.itemNotFound = error else { return XCTFail("\(error)") }
        }
    }

    func testStoreWithoutLegacyDoesNotFallBack() {
        let store = store(primary: MemoryBackend(), legacy: nil)
        XCTAssertThrowsError(try store.get(account: "nope"))
        XCTAssertEqual(store.migrateLegacyItems(), 0)
    }

    /// The real login keychain, with a throw-away service name.
    func testLegacyKeychainRoundTrip() throws {
        let store = KeychainStore(service: "com.feerichnii.VPSManager.test-\(UUID().uuidString)")
        let account = "roundtrip"
        do {
            try store.set(Data("one".utf8), account: account)
        } catch {
            throw XCTSkip("Keychain недоступен в этой среде: \(error)")
        }
        defer { try? store.delete(account: account) }
        XCTAssertEqual(try store.get(account: account), Data("one".utf8))
        try store.set(Data("two".utf8), account: account)
        XCTAssertEqual(try store.get(account: account), Data("two".utf8))
        try store.delete(account: account)
        XCTAssertThrowsError(try store.get(account: account))
    }
}
