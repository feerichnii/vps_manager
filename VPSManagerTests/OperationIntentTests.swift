import XCTest
@testable import VPSManager

/// Mutations whose outcome the app does not know.
final class OperationIntentTests: XCTestCase {
    private var directory: URL!
    private var intents: OperationIntentStore { OperationIntentStore(directory: directory.appending(path: "intents")) }
    private var journal: OperationStore { OperationStore(directory: directory.appending(path: "operations")) }
    private let offline = SSHConnectionPool(keyProvider: { _ in throw SSHError.noKeyConfigured })
    private let server = ServerConfig(
        id: UUID(), name: "ingress", host: "192.0.2.1", port: 22, username: "root",
        keyID: UUID(), hostKey: nil, monitoringEnabled: false, monitoringInterval: 10
    )

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appending(path: "intents-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func intent(_ id: String = "op-1", at date: Date = Date(timeIntervalSince1970: 1_800_000_000)) -> OperationIntent {
        OperationIntent(id: id, serverID: server.id, serverName: server.name, host: server.host, port: server.port,
                        kind: "apply", params: "", startedAt: date)
    }

    private func loaded() -> [OperationIntent]? {
        if case .loaded(let list) = intents.load() { return list }
        return nil
    }

    @MainActor
    private func deployer() -> ChainDeployer {
        ChainDeployer(pool: offline, store: journal,
                      pending: PendingCleanupStore(url: directory.appending(path: "pending.json")), intents: intents)
    }

    private var chain: ChainConfig {
        ChainConfig(id: UUID(uuidString: "00000000-0000-4000-8000-0000000000AA")!, name: "c", localSocksPort: 1080,
                    nodes: [.init(id: UUID(), server: server, role: .ingress, order: 0, linkName: nil)])
    }

    func testIntentsSurviveRestartInOrderWithPrivatePermissions() throws {
        XCTAssertEqual(loaded(), [])
        let newer = intent("op-2", at: Date(timeIntervalSince1970: 1_800_000_100))
        try intents.record(newer)
        try intents.record(intent())
        XCTAssertEqual(loaded(), [intent(), newer])
        let mode = try FileManager.default.attributesOfItem(atPath: intents.directory.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o700)
        intents.finish("op-1")
        intents.finish("op-1")
        XCTAssertEqual(loaded(), [newer])
    }

    func testCorruptIntentIsUnreadableNotEmpty() throws {
        try intents.record(intent())
        try Data("{bad".utf8).write(to: intents.directory.appending(path: "op-9.json"))
        XCTAssertNil(loaded())
    }

    @MainActor
    func testUnreachableServerKeepsTheIntentAndSaysSo() async throws {
        try intents.record(intent())
        let deployer = deployer()
        await deployer.reconcile(chain)
        XCTAssertEqual(loaded(), [intent()])
        XCTAssertTrue(deployer.lastError?.contains("исход по-прежнему неизвестен") == true, deployer.lastError ?? "nil")
    }

    @MainActor
    func testReconcileWithoutAnAnswerKeepsStepsUnknown() async throws {
        let chain = chain
        try intents.record(intent())
        try journal.save(DeployOperation(
            id: UUID(), chainID: chain.id, startedAt: .now, finishedAt: nil, status: .running,
            plannedServers: [server.name],
            plannedNodes: [.init(nodeID: chain.nodes[0].id, serverID: server.id, serverName: server.name,
                                 host: server.host, port: server.port)],
            steps: [.init(server: server.name, title: "apply", state: .running, detail: nil, remoteOperationID: "op-1")]
        ))
        let deployer = deployer()
        await deployer.reconcile(chain)
        let record = try XCTUnwrap(journal.loadAll().first)
        XCTAssertEqual(record.status, .interrupted)
        XCTAssertEqual(record.steps.first?.state, .unknown)
        XCTAssertTrue(record.reconcileNote?.contains("Непроверенных шагов: 2") == true, record.reconcileNote ?? "nil")
        XCTAssertEqual(loaded(), [intent()])
    }

    @MainActor
    func testReconcileRefusesANodeThatMoved() async throws {
        let chain = chain
        try journal.save(DeployOperation(
            id: UUID(), chainID: chain.id, startedAt: .now, finishedAt: nil, status: .interrupted,
            plannedServers: [server.name],
            plannedNodes: [.init(nodeID: chain.nodes[0].id, serverID: server.id, serverName: server.name,
                                 host: "192.0.2.99", port: 22)],
            steps: [.init(server: server.name, title: "apply", state: .unknown, detail: nil, remoteOperationID: "op-1")]
        ))
        await deployer().reconcile(chain)
        let record = try XCTUnwrap(journal.loadAll().first)
        XCTAssertTrue(record.reconcileNote?.contains("конфликт идентичности") == true, record.reconcileNote ?? "nil")
        XCTAssertEqual(record.steps.first?.state, .unknown)
    }
}
