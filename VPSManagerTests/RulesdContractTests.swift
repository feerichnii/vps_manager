import XCTest
@testable import VPSManager

/// Decodes every golden response of rulesd (server/internal/cli/testdata) with the app's types.
/// The Go tests produce these files, so a contract change on either side breaks one of the two test suites.
final class RulesdContractTests: XCTestCase {
    private static let testdata = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("server/internal/cli/testdata")

    private func result(_ name: String, exitCode: Int = 0) throws -> ExecResult {
        let url = Self.testdata.appendingPathComponent("\(name).golden.json")
        let text = try String(contentsOf: url, encoding: .utf8)
        return ExecResult(stdout: text, stderr: "", exitCode: exitCode, duration: 0)
    }

    private func decode<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        try RulesdClient.decode(type, from: result(name))
    }

    func testVersion() throws {
        let installed = try decode(RulesdVersion.self, "version_installed")
        XCTAssertEqual(installed.api, RulesdClient.supportedAPI)
        XCTAssertTrue(installed.installed)
        XCTAssertEqual(installed.role, "ingress")
        XCTAssertFalse(try decode(RulesdVersion.self, "version_not_installed").installed)
    }

    func testRulesAndNode() throws {
        let rules = try decode(RulesSet.self, "rules_show")
        XCTAssertEqual(rules.default, "egress")
        XCTAssertEqual(rules.rules.map(\.match), [.domainSuffix, .ipCIDR])
        XCTAssertTrue(try decode(RevisionChange.self, "rules_replace").changed)

        let node = try decode(NodeDescription.self, "node_show")
        XCTAssertEqual(node.socksPort, 1080)
        XCTAssertEqual(node.targets, ["direct", "egress"])
        XCTAssertTrue(try decode(RevisionChange.self, "node_set").changed)
    }

    func testRouteDiffApplyHistory() throws {
        let route = try decode(RouteResult.self, "route_ip")
        XCTAssertEqual(route.match?.index, 1)
        XCTAssertEqual(route.resolved, "egress")

        let pending = try decode(RulesDiff.self, "diff_pending")
        XCTAssertTrue(pending.pending)
        XCTAssertEqual(pending.default?.to, "direct")
        XCTAssertEqual(pending.added.first?.value, "new.example.org")
        XCTAssertFalse(try decode(RulesDiff.self, "diff_clean").pending)
        XCTAssertNil(try decode(RulesDiff.self, "diff_clean").default)
        XCTAssertTrue(try decode(RulesDiff.self, "diff_never_applied").nodeChanged)

        XCTAssertTrue(try decode(ApplyResult.self, "apply").changed)
        XCTAssertNotNil(try decode(ApplyResult.self, "rollback").restoredID)
        XCTAssertEqual(try decode(HistoryList.self, "history").entries.first?.applied, true)
    }

    func testInstallAndLinks() throws {
        let install = try decode(InstallResult.self, "install_ingress")
        XCTAssertTrue(install.changed)
        XCTAssertFalse(try decode(InstallResult.self, "install_again").changed)
        XCTAssertTrue(try decode(UninstallResult.self, "uninstall").changed)

        let auth = try decode(LinkAuthorization.self, "link_authorize")
        XCTAssertEqual(auth.user, "selfvpn-link")
        XCTAssertNotNil(auth.hostKey)
        let added = try decode(LinkAdded.self, "link_add")
        XCTAssertEqual(added.group, "egress")
        XCTAssertTrue(added.listening)
        let ordered = try decode(LinkOrdered.self, "link_order")
        XCTAssertEqual(ordered.members, ["egress-2", "egress-1"])
        XCTAssertTrue(ordered.changed)
        XCTAssertEqual(try decode(LinkRemoved.self, "link_remove").removedGroups, ["egress"])
    }

    func testDoctor() throws {
        XCTAssertTrue(try decode(DoctorReport.self, "doctor").ok)
        XCTAssertFalse(try decode(DoctorReport.self, "doctor_not_installed").ok)
    }

    func testErrorsBecomeRulesdError() throws {
        for (name, code) in [
            ("error_not_installed", "not_installed"),
            ("error_validation", "validation"),
            ("error_mihomo_check_failed", "mihomo_check_failed"),
        ] {
            XCTAssertThrowsError(try RulesdClient.decode(RulesSet.self, from: result(name, exitCode: 1))) { error in
                XCTAssertEqual((error as? RulesdError)?.code, code, name)
            }
        }
    }

    // MARK: - Additive fields and new codes (T04)

    private func decodeText<T: Decodable>(_ type: T.Type, _ text: String, exitCode: Int = 0) throws -> T {
        try RulesdClient.decode(type, from: ExecResult(stdout: text, stderr: "", exitCode: exitCode, duration: 0))
    }

    private func golden(_ name: String) throws -> String {
        try String(contentsOf: Self.testdata.appendingPathComponent("\(name).golden.json"), encoding: .utf8)
    }

    func testOldResponsesMeanUnknownNotHealthy() throws {
        let status = try decode(NodeStatus.self, "status_legacy")
        XCTAssertEqual(status.role, "ingress")
        XCTAssertFalse(status.mihomo.active)
        XCTAssertNil(status.operationID)
        XCTAssertEqual(status.runtimeState, .unknown)
        XCTAssertNil(status.recoveryRequired)

        for name in ["apply_legacy", "rollback_legacy"] {
            let result = try decode(ApplyResult.self, name)
            XCTAssertNil(result.operationID, name)
            XCTAssertEqual(result.runtimeState, .unknown, name)
            XCTAssertNil(result.recoveryRequired, name)
        }
    }

    /// T08: the server proves readiness (unit + listener owner + SOCKS + controller) and says so.
    func testLiveResponsesCarryProvenRuntimeState() throws {
        let apply = try decode(ApplyResult.self, "apply")
        XCTAssertEqual(apply.runtimeState, .healthy)
        XCTAssertEqual(apply.operationID, "<operation-id>", "T09: every apply is journaled")
        XCTAssertEqual(try decode(ApplyResult.self, "rollback").runtimeState, .healthy)
        let stopped = try decode(NodeStatus.self, "status")
        XCTAssertFalse(stopped.mihomo.active)
        XCTAssertEqual(stopped.runtimeState, .down)
    }

    func testNewResponsesCarryOperationFields() throws {
        let apply = try decode(ApplyResult.self, "apply_operation")
        XCTAssertEqual(apply.operationID, "op-20261228T120000Z-0001")
        XCTAssertEqual(apply.runtimeState, .degraded)
        XCTAssertEqual(apply.recoveryRequired, true)
        XCTAssertTrue(apply.changed)

        let rollback = try decode(ApplyResult.self, "rollback_operation")
        XCTAssertNotNil(rollback.restoredID)
        XCTAssertEqual(rollback.operationID, "op-20261228T120000Z-0001")

        let status = try decode(NodeStatus.self, "status_operation")
        XCTAssertEqual(status.runtimeState, .healthy)
        XCTAssertNil(status.recoveryRequired, "false is omitted on the wire and stays «not said»")
    }

    func testUnknownFieldsAndValuesAreTolerated() throws {
        let text = try golden("status_operation")
            .replacingOccurrences(of: "\"runtime_state\": \"healthy\"", with: "\"runtime_state\": \"rebooting\", \"from_the_future\": {\"x\": 1}")
        let status = try decodeText(NodeStatus.self, text)
        XCTAssertEqual(status.runtimeState, .unknown, "an unknown state is not healthy")
        XCTAssertEqual(status.operationID, "op-20261228T120000Z-0001")
    }

    func testMissingRequiredFieldIsAContractError() throws {
        let text = try golden("status").replacingOccurrences(of: "\"role\": \"ingress\",", with: "")
        XCTAssertThrowsError(try decodeText(NodeStatus.self, text)) { error in
            guard case .transport(let message) = error as? RulesdError else { return XCTFail("\(error)") }
            XCTAssertTrue(message.contains("контракт"), message)
        }
        let wrongType = try golden("apply_operation").replacingOccurrences(of: "\"recovery_required\": true", with: "\"recovery_required\": \"yes\"")
        XCTAssertThrowsError(try decodeText(ApplyResult.self, wrongType))
    }

    func testMalformedResponseIsATransportError() {
        for text in ["{\"role\": ", "", "not json", "[]"] {
            XCTAssertThrowsError(try decodeText(NodeStatus.self, text), text) { error in
                guard case .transport = error as? RulesdError else { return XCTFail("\(text): \(error)") }
            }
        }
    }

    func testNewErrorCodesAreRecognised() throws {
        for (name, kind) in [
            ("error_busy", RulesdError.Kind.busy),
            ("error_timeout", .timeout),
            ("error_recovery_required", .recoveryRequired),
            ("error_not_installed", .notInstalled),
        ] {
            XCTAssertThrowsError(try RulesdClient.decode(ApplyResult.self, from: result(name, exitCode: 1))) { error in
                XCTAssertEqual((error as? RulesdError)?.kind, kind, name)
            }
        }
        let unknown = RulesdError.server(code: "from_the_future", message: "m", detail: nil)
        XCTAssertNil(unknown.kind)
        XCTAssertEqual(unknown.code, "from_the_future")
        XCTAssertTrue(RulesdError.server(code: "timeout", message: "m", detail: nil).localizedDescription.contains("неизвестен"))
    }

    func testSudoPasswordPromptIsExplained() {
        let output = ExecResult(stdout: "", stderr: "sudo: a password is required", exitCode: 1, duration: 0)
        XCTAssertThrowsError(try RulesdClient.decode(RulesSet.self, from: output)) { error in
            XCTAssertTrue(error.localizedDescription.contains("sudo -n"))
        }
    }

    // MARK: - No-op apply (T11)

    func testApplyReportsWhetherMihomoWasRestarted() throws {
        let applied = try decode(ApplyResult.self, "apply")
        XCTAssertEqual(applied.configChanged, true)
        XCTAssertEqual(applied.runtimeRepaired, false)
        XCTAssertEqual(applied.outcome, "применено")

        let legacy = try decode(ApplyResult.self, "apply_legacy")
        XCTAssertNil(legacy.configChanged)
        XCTAssertNil(legacy.runtimeRepaired)
        XCTAssertEqual(legacy.outcome, "применено")

        let text = try result("apply").stdout
        let noop = try decodeText(ApplyResult.self, text
            .replacingOccurrences(of: "\"changed\": true", with: "\"changed\": false")
            .replacingOccurrences(of: "\"config_changed\": true", with: "\"config_changed\": false"))
        XCTAssertEqual(noop.outcome, "без изменений, mihomo не перезапускался")
        let repaired = try decodeText(ApplyResult.self, text
            .replacingOccurrences(of: "\"config_changed\": true", with: "\"config_changed\": false")
            .replacingOccurrences(of: "\"runtime_repaired\": false", with: "\"runtime_repaired\": true"))
        XCTAssertTrue(repaired.outcome.contains("перезапущен"))
    }

    // MARK: - Secret generation (T10)

    func testSecretChangedIsAdditiveAndCounted() throws {
        XCTAssertEqual(try decode(RulesDiff.self, "diff_clean").secretChanged, false)
        XCTAssertNil(try decode(RulesDiff.self, "diff_never_applied").secretChanged, "nothing applied yet: unknown")
        XCTAssertEqual(try decode(NodeStatus.self, "status").secretChanged, false)
        XCTAssertNil(try decode(NodeStatus.self, "status_legacy").secretChanged, "older rulesd: unknown")

        let clean = try decode(RulesDiff.self, "diff_clean")
        let secretOnly = try decodeText(RulesDiff.self, try result("diff_clean").stdout
            .replacingOccurrences(of: "\"pending\": false", with: "\"pending\": true")
            .replacingOccurrences(of: "\"secret_changed\": false", with: "\"secret_changed\": true"))
        XCTAssertEqual(secretOnly.secretChanged, true)
        let unknown = try decodeText(RulesDiff.self, try result("diff_clean").stdout
            .replacingOccurrences(of: "\"pending\": false", with: "\"pending\": true")
            .replacingOccurrences(of: "  \"secret_changed\": false,\n", with: ""))
        XCTAssertNil(unknown.secretChanged)

        typealias State = ChainStatusService.NodeState
        XCTAssertEqual(ChainStatusService.pendingChanges([UUID(): State(diff: clean)]), 0)
        XCTAssertEqual(ChainStatusService.pendingChanges([UUID(): State(diff: secretOnly)]), 1, "a secret-only change is pending")
        XCTAssertEqual(ChainStatusService.pendingChanges([UUID(): State(diff: unknown)]), 1, "unconfirmed secrets are pending")
    }

    // MARK: - Health needs evidence (T04)

    private func chain() -> ChainConfig {
        let ingress = Server(name: "in", host: "192.0.2.1", username: "root")
        let egress = Server(name: "out", host: "192.0.2.2", username: "root")
        let chain = Chain(name: "c")
        let nodes = [
            ChainNode(chainID: chain.id, serverID: ingress.id, role: .ingress),
            ChainNode(chainID: chain.id, serverID: egress.id, role: .egress, linkName: "egress-1"),
        ]
        return chain.config(nodes: nodes, servers: [ingress, egress])
    }

    private func status(
        controller: Bool = true, alive: Bool? = true, runtime: RulesdRuntimeState = .unknown, recovery: Bool? = nil
    ) -> NodeStatus {
        NodeStatus(
            role: "ingress",
            mihomo: .init(active: true, controller: controller, controllerError: nil),
            links: [.init(name: "egress-1", host: "192.0.2.2", port: 22, user: "selfvpn-link", localPort: 16001,
                          remotePort: 1080, unit: "active", listening: true, inNode: true, alive: alive, delayMS: 40)],
            groups: [.init(name: "egress", type: "fallback", now: "egress-1", members: [])],
            authorized: [],
            runtimeState: runtime,
            recoveryRequired: recovery
        )
    }

    private func health(ingress: NodeStatus, egress: NodeStatus? = nil) -> ChainStatusService.Health {
        let config = chain()
        let egressStatus = egress ?? NodeStatus(
            role: "egress", mihomo: .init(active: true, controller: true, controllerError: nil),
            links: [], groups: [], authorized: ["ingress"]
        )
        return ChainStatusService.health(config: config, nodes: [
            config.ingress!.id: .init(status: ingress, checkedAt: .now),
            config.egress[0].id: .init(status: egressStatus, checkedAt: .now),
        ])
    }

    func testStatusWithoutEvidenceIsNotHealthy() {
        XCTAssertEqual(health(ingress: status()), .ok, "controller answered and the link is alive")
        XCTAssertEqual(health(ingress: status(controller: false, alive: nil)), .unknown, "no controller, no data")
        XCTAssertEqual(health(ingress: status(alive: nil)), .unknown, "no health check yet")
        XCTAssertEqual(health(ingress: status(controller: false, alive: nil, runtime: .healthy)), .unknown,
                       "a claim without evidence is not enough")
    }

    func testServerReportedStatesAreHonoured() {
        guard case .degraded = health(ingress: status(runtime: .degraded)) else { return XCTFail("degraded") }
        guard case .down = health(ingress: status(runtime: .down)) else { return XCTFail("down") }
        let broken = NodeStatus(
            role: "egress", mihomo: .init(active: true, controller: true, controllerError: nil),
            links: [], groups: [], authorized: [], recoveryRequired: true
        )
        guard case .down(let why) = health(ingress: status(), egress: broken) else { return XCTFail("recovery") }
        XCTAssertTrue(why.contains("восстановление"), why)
    }

    func testUnfinishedServerOperationDegradesTheChain() {
        var egress = NodeStatus(
            role: "egress", mihomo: .init(active: true, controller: true, controllerError: nil),
            links: [], groups: [], authorized: [], recoveryPending: true
        )
        guard case .degraded(let why) = health(ingress: status(), egress: egress) else { return XCTFail("pending") }
        XCTAssertTrue(why.contains("незакрытая операция"), why)
        egress.recoveryPending = nil
        egress.installPending = true
        guard case .degraded(let install) = health(ingress: status(), egress: egress) else { return XCTFail("install") }
        XCTAssertTrue(install.contains("прерванное обновление"), install)
        egress.installPending = nil
        egress.recoveryJournalError = "журнал повреждён"
        guard case .degraded(let broken) = health(ingress: status(), egress: egress) else { return XCTFail("journal") }
        XCTAssertTrue(broken.contains("журнал повреждён"), broken)
    }

    // MARK: - Operation status (T12)

    func testOperationStatusTellsCommittedFromRolledBack() throws {
        XCTAssertTrue(try decode(RulesdVersion.self, "version_installed").supports(RulesdClient.operationFeature))
        let legacy = try decodeText(RulesdVersion.self, #"{"api":1,"rulesd":"0.3.0","mihomo":"","installed":true,"role":"ingress"}"#)
        XCTAssertFalse(legacy.supports(RulesdClient.operationFeature), "older server: no IDs, no status query")

        let done = try decode(OperationStatusResponse.self, "operation")
        XCTAssertEqual(done.operation.outcome, .committed)
        XCTAssertTrue(done.operation.finished)
        XCTAssertFalse(done.running)
        XCTAssertEqual(done.operation.result?.runtimeState, .healthy)
        XCTAssertEqual(done.operation.result?.operationID, "<operation-id>")

        func phase(_ phase: String, finished: Bool) throws -> OperationStatus {
            try decodeText(OperationStatusResponse.self, """
            {"operation":{"id":"op-x","kind":"apply","phase":"\(phase)","finished":\(finished),
             "started_at":"t","updated_at":"t"},"running":false}
            """).operation
        }
        XCTAssertEqual(try phase("rolled_back", finished: true).outcome, .rolledBack)
        XCTAssertEqual(try phase("rejected", finished: true).outcome, .rolledBack)
        XCTAssertEqual(try phase("recovery_required", finished: false).outcome, .recoveryRequired)
        XCTAssertEqual(try phase("restarted", finished: false).outcome, .unknown)
        XCTAssertEqual(try phase("a_future_phase", finished: true).outcome, .unknown, "an unknown phase is not success")

        let id = RulesdClient.newOperationID()
        XCTAssertNotNil(id.range(of: #"^op-\d{8}T\d{6}\.\d{3}Z-[0-9a-f]{12}$"#, options: .regularExpression), id)
        XCTAssertNotEqual(id, RulesdClient.newOperationID())
    }

    func testCommandQuotesEveryArgument() {
        let command = RulesdClient.command(["route", "a'b.example"])
        XCTAssertTrue(command.contains("'/usr/local/bin/rulesd' 'route' 'a'\\''b.example' '--json'"), command)
        XCTAssertTrue(command.contains("sudo -n"))
    }

    func testUninstallLeftoverProbeLooksPastTheMissingBinary() {
        let purge = RulesdClient.leftoverProbe(purge: true)
        XCTAssertTrue(purge.contains("/usr/local/lib/selfvpn"), purge)
        XCTAssertTrue(purge.contains("/etc/selfvpn"), purge)
        XCTAssertTrue(purge.contains("id -u selfvpn"), purge)
        XCTAssertTrue(purge.contains("sudo -n") || purge.contains("id -u"), purge)
        let keep = RulesdClient.leftoverProbe(purge: false)
        XCTAssertFalse(keep.contains("/etc/selfvpn"), keep)
        XCTAssertTrue(keep.contains("/usr/local/lib/selfvpn"), keep)
    }
}
