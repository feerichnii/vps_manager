import Security
import XCTest
@testable import VPSManager

final class MemoryBackend: KeychainBackend, @unchecked Sendable { // `items` is only accessed under `lock`
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    var failWrites = false
    /// Thrown by `get` for an existing item (e.g. `errSecAuthFailed` when the user denies access).
    var readError: KeychainError?
    var deleteError: KeychainError?

    init(_ items: [String: Data] = [:]) { self.items = items }

    func set(_ data: Data, account: String) throws {
        if failWrites { throw KeychainError.unexpectedStatus(-34018) }
        lock.withLock { items[account] = data }
    }

    func get(account: String) throws -> Data {
        guard let data = lock.withLock({ items[account] }) else { throw KeychainError.itemNotFound }
        if let readError { throw readError }
        return data
    }

    func delete(account: String) throws {
        if let deleteError { throw deleteError }
        lock.withLock { items[account] = nil }
    }

    func contains(_ account: String) -> Bool { lock.withLock { items[account] != nil } }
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

/// T02: a Keychain error must never look like "no proxy" and must never delete or replace the proxy.
final class ProxySecretStoreTests: XCTestCase {
    private let chainID = UUID()
    private var suite = ""
    private var defaults: UserDefaults!
    private let backend = MemoryBackend()
    private let secret = "socks5://user:pass@proxy.invalid:1080"

    override func setUp() {
        suite = "vpsm-proxy-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    private var store: ProxySecretStore {
        ProxySecretStore(keychain: KeychainStore(service: "test", primary: backend), defaults: defaults)
    }

    private var account: String { ProxySecretStore.account(chainID) }

    func testNotFoundIsAbsentAndDeniedIsUnavailable() throws {
        XCTAssertEqual(store.state(for: chainID), .absent)

        try backend.set(Data(secret.utf8), account: account)
        XCTAssertEqual(store.state(for: chainID), .present(secret))

        backend.readError = .unexpectedStatus(errSecAuthFailed)
        guard case .unavailable(let reason) = store.state(for: chainID) else {
            return XCTFail("a denied read is not absent")
        }
        XCTAssertFalse(reason.contains(secret) || reason.contains("user:pass@"), "the reason never carries the value")
        XCTAssertFalse(store.isRemovalPending(for: chainID), "reading does not touch the removal intent")
    }

    func testDeployIsRefusedWhileTheSecretIsUnavailable() throws {
        try backend.set(Data(secret.utf8), account: account)
        backend.readError = .unexpectedStatus(errSecInteractionNotAllowed)
        guard case .failure(let error) = store.deployPlan(for: chainID) else {
            return XCTFail("deploy must not start with an unreadable secret")
        }
        XCTAssertFalse(error.localizedDescription.contains(secret))

        backend.readError = nil
        XCTAssertEqual(try store.deployPlan(for: chainID).get(), ProxySecretStore.DeployPlan(proxyURL: secret, removeProxy: false))
    }

    func testFailedWriteKeepsThePreviousStateAndIntent() throws {
        try backend.set(Data(secret.utf8), account: account)
        try store.remove(for: chainID)
        XCTAssertTrue(store.isRemovalPending(for: chainID))

        backend.failWrites = true
        XCTAssertThrowsError(try store.set("http://other.invalid:8080", for: chainID))
        XCTAssertEqual(store.state(for: chainID), .absent)
        XCTAssertTrue(store.isRemovalPending(for: chainID), "the intent is cleared only after a confirmed write")
    }

    func testFailedDeleteKeepsTheIntentAndThrows() throws {
        try backend.set(Data(secret.utf8), account: account)
        backend.deleteError = .unexpectedStatus(errSecAuthFailed)
        XCTAssertThrowsError(try store.remove(for: chainID))
        XCTAssertTrue(store.isRemovalPending(for: chainID))
        XCTAssertTrue(backend.contains(account))
    }

    func testRemovalIntentSurvivesUntilDeployConfirms() throws {
        try backend.set(Data(secret.utf8), account: account)
        try store.apply(.remove, for: chainID)
        XCTAssertEqual(try store.deployPlan(for: chainID).get(), ProxySecretStore.DeployPlan(proxyURL: nil, removeProxy: true))
        // A failed or partial deploy returns no outcome, so nobody calls finishRemoval: the next deploy retries.
        XCTAssertEqual(try store.deployPlan(for: chainID).get(), ProxySecretStore.DeployPlan(proxyURL: nil, removeProxy: true))
        store.finishRemoval(for: chainID)
        XCTAssertEqual(try store.deployPlan(for: chainID).get(), ProxySecretStore.DeployPlan(proxyURL: nil, removeProxy: false))
    }

    func testRemovingAnAbsentProxyRecordsNoIntent() throws {
        try store.remove(for: chainID)
        XCTAssertFalse(store.isRemovalPending(for: chainID))
    }

    func testReopenedWizardWithUnavailableSecretChangesNothing() throws {
        try backend.set(Data(secret.utf8), account: account)
        backend.readError = .unexpectedStatus(errSecAuthFailed)
        let state = store.state(for: chainID)
        // The field is empty and disabled; whatever mode is left over, saving must not remove or replace anything.
        for mode in [ProxySecretStore.Mode.unchanged, .replace, .remove] {
            let edit = ProxySecretStore.edit(for: state, mode: mode, input: "")
            XCTAssertEqual(edit, .unchanged, "\(mode)")
            try store.apply(edit, for: chainID)
        }
        XCTAssertTrue(backend.contains(account))
        XCTAssertFalse(store.isRemovalPending(for: chainID))
    }

    func testWizardEdits() {
        XCTAssertEqual(ProxySecretStore.edit(for: .present(secret), mode: .unchanged, input: ""), .unchanged)
        XCTAssertEqual(ProxySecretStore.edit(for: .present(secret), mode: .replace, input: "  http://x.invalid:1 \n"), .replace("http://x.invalid:1"))
        XCTAssertEqual(ProxySecretStore.edit(for: .present(secret), mode: .replace, input: "  "), .unchanged, "an empty field is not a removal")
        XCTAssertEqual(ProxySecretStore.edit(for: .present(secret), mode: .remove, input: ""), .remove)
        XCTAssertEqual(ProxySecretStore.edit(for: .absent, mode: .remove, input: ""), .unchanged)
    }
}
