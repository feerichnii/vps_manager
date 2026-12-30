import XCTest
@testable import VPSManager

final class ChainLogicTests: XCTestCase {
    func testChainScreenNamesPendingUnknownDegradedAndRecovery() {
        let recovery = NodeStatus(
            role: "egress", mihomo: .init(active: true, controller: true, controllerError: nil),
            links: [], groups: [], authorized: [], runtimeState: .unknown, recoveryRequired: true
        )
        let detail = ChainPresentation.nodeDetail(error: nil, status: recovery, diff: nil)
        XCTAssertTrue(detail?.contains("нужно ручное восстановление") == true, detail ?? "")
        var interrupted = recovery
        interrupted.recoveryRequired = nil
        interrupted.installPending = true
        XCTAssertTrue(ChainPresentation.nodeDetail(error: nil, status: interrupted, diff: nil)?.contains("прерванное обновление") == true)
        XCTAssertFalse(detail?.contains("состояние неизвестно") == true, "an omitted runtime_state is not shown as a node fault")

        let degraded = NodeStatus(
            role: "ingress", mihomo: .init(active: true, controller: true, controllerError: nil),
            links: [], groups: [], authorized: [], runtimeState: .degraded
        )
        XCTAssertTrue(ChainPresentation.nodeDetail(error: nil, status: degraded, diff: nil)?.contains("деградация") == true)
        XCTAssertEqual(ChainPresentation.withPending("связь недоступна", pending: 2), "связь недоступна · не применено: 2")
        XCTAssertEqual(ChainPresentation.withPending("связь недоступна", pending: 0), "связь недоступна")
        XCTAssertEqual(ChainPresentation.nodeDetail(error: nil, status: nil, diff: nil), nil)
    }

    func testRuleInputMirrorsServerNormalization() {
        XCTAssertEqual(RuleInput.normalize(" *.Yandex.RU. ", match: .domainSuffix), "yandex.ru")
        XCTAssertEqual(RuleInput.normalize(".ru", match: .domainSuffix), "ru")
        XCTAssertNil(RuleInput.normalize("evil.com,REJECT", match: .domainSuffix))
        XCTAssertEqual(RuleInput.normalize("Пример.РФ", match: .domain), "xn--e1afmkfd.xn--p1ai")
        XCTAssertNil(RuleInput.normalize("при мер.рф", match: .domain))
        XCTAssertEqual(RuleInput.normalize("https://user@example.com:8443/path?q=1", match: .domainSuffix), "example.com")
        XCTAssertNil(RuleInput.normalize("-a.com", match: .domain))
        XCTAssertEqual(RuleInput.normalize("203.0.113.0/24", match: .ipCIDR), "203.0.113.0/24")
        XCTAssertEqual(RuleInput.normalize("2001:db8::/32", match: .ipCIDR), "2001:db8::/32")
        XCTAssertNil(RuleInput.normalize("1.2.3.0/33", match: .ipCIDR))
        XCTAssertNil(RuleInput.normalize("1.2.3/24", match: .ipCIDR))
    }

    func testPunycodeMatchesReferenceValues() {
        XCTAssertEqual(Punycode.encode(label: "example"), "example")
        XCTAssertEqual(Punycode.encode(label: "bücher"), "xn--bcher-kva")
        XCTAssertEqual(Punycode.encode(label: "президент"), "xn--d1abbgf6aiiy")
        XCTAssertEqual(Punycode.encode(label: "例え"), "xn--r8jz45g")
        XCTAssertNil(Punycode.encode(label: "a😀"))
    }

    func testRuleHintExplainsOnlyInvalidValues() {
        XCTAssertNil(RuleInput.hint("", match: .domain))
        XCTAssertNil(RuleInput.hint("example.com", match: .domain))
        XCTAssertNotNil(RuleInput.hint("a b", match: .domain))
        XCTAssertNotNil(RuleInput.hint("1.2.3", match: .ipCIDR))
        XCTAssertEqual(RuleInput.routeTarget(" https://example.com/a "), "example.com")
        XCTAssertEqual(RuleInput.routeTarget("example.com:443"), "example.com:443")
    }

    func testChainVerdictNeedsTunnelAndTraffic() {
        func verdict(
            _ nodes: ChainStatusService.Health, _ tunnel: TunnelService.State,
            _ traffic: TunnelService.TrafficState = .unknown, expected: String? = nil
        ) -> ChainStatusService.Health {
            ChainStatusService.combine(nodes: nodes, tunnel: tunnel, traffic: traffic, expectedIP: expected)
        }
        let up = TunnelService.State.up(latencyMS: 5)
        XCTAssertEqual(verdict(.ok, .stopped), .off, "healthy servers without a tunnel carry nothing")
        XCTAssertEqual(verdict(.ok, up), .ok)
        XCTAssertEqual(verdict(.down("x"), .stopped), .off, "stopped tunnel has one verdict regardless of node checks")
        XCTAssertEqual(verdict(.degraded("x"), up), .degraded("x"))
        guard case .down = verdict(.ok, .failed("порт занят")) else { return XCTFail("a failed tunnel is a failure") }
        guard case .degraded = verdict(.ok, up, .failed(.unreachable("нет ответа"))) else {
            return XCTFail("an external probe failure is degraded, not down (T08)")
        }
        XCTAssertEqual(verdict(.down("x"), up, .failed(.unreachable("нет ответа"))), .down("x"), "local evidence still wins")
        XCTAssertEqual(verdict(.ok, up, .failed(.probeUnavailable("503"))), .ok)
        let seen = TunnelService.TrafficState.ok(ip: "198.51.100.7", latencyMS: 1, at: .now)
        XCTAssertEqual(verdict(.ok, up, seen, expected: "198.51.100.7"), .ok)
        guard case .degraded = verdict(.ok, up, seen, expected: "203.0.113.10") else { return XCTFail("wrong exit address") }
        XCTAssertEqual(
            ChainStatusService.combine(nodes: .ok, tunnel: up, traffic: .unknown, expectedIP: nil, networkAvailable: false),
            .unknown
        )
        // F16: a stopped tunnel is "off" even without network and whatever the servers said.
        XCTAssertEqual(
            ChainStatusService.combine(nodes: .down("x"), tunnel: .stopped, traffic: .unknown, expectedIP: nil, networkAvailable: false),
            .off
        )
    }

    func testSurgeSnippetExcludesTheAppAndIngress() {
        let ip = SurgeSnippet.text(port: 1080, ingressHost: "198.51.100.7")
        XCTAssertTrue(ip.contains("PROCESS-NAME,VPSManager,DIRECT"))
        XCTAssertTrue(ip.contains("IP-CIDR,198.51.100.7/32,DIRECT,no-resolve"))
        XCTAssertTrue(ip.contains("socks5, 127.0.0.1, 1080"))
        XCTAssertTrue(SurgeSnippet.text(port: 1080, ingressHost: "in.example.net").contains("DOMAIN,in.example.net,DIRECT"))
    }

    func testTunnelFingerprintIgnoresDisplayNameAndNoticesTransportChanges() {
        let chainID = UUID()
        let base = ServerConfig(
            id: UUID(), name: "ingress", host: "203.0.113.5", port: 22, username: "root", keyID: nil,
            hostKey: "ssh-ed25519 AAAAC3Nza", monitoringEnabled: false, monitoringInterval: 10, agentKeyFingerprint: "SHA256:abc"
        )
        let original = TunnelFingerprint(chainID: chainID, ingress: base, localPort: 1080, remotePort: 1080, mode: .app)
        var renamed = base
        renamed = ServerConfig(
            id: base.id, name: "другое имя", host: base.host, port: base.port, username: base.username, keyID: base.keyID,
            hostKey: base.hostKey, monitoringEnabled: true, monitoringInterval: 30, agentKeyFingerprint: base.agentKeyFingerprint
        )
        XCTAssertEqual(original, TunnelFingerprint(chainID: chainID, ingress: renamed, localPort: 1080, remotePort: 1080, mode: .app))

        let moved = ServerConfig(
            id: base.id, name: base.name, host: "203.0.113.9", port: base.port, username: base.username, keyID: base.keyID,
            hostKey: base.hostKey, monitoringEnabled: false, monitoringInterval: 10, agentKeyFingerprint: base.agentKeyFingerprint
        )
        XCTAssertNotEqual(original, TunnelFingerprint(chainID: chainID, ingress: moved, localPort: 1080, remotePort: 1080, mode: .app))
        XCTAssertNotEqual(original, TunnelFingerprint(chainID: chainID, ingress: base, localPort: 1081, remotePort: 1080, mode: .app))
        XCTAssertNotEqual(original, TunnelFingerprint(chainID: chainID, ingress: base, localPort: 1080, remotePort: 1080, mode: .service))
        let rekeyed = ServerConfig(
            id: base.id, name: base.name, host: base.host, port: base.port, username: base.username, keyID: base.keyID,
            hostKey: "ssh-ed25519 AAAANEW", monitoringEnabled: false, monitoringInterval: 10, agentKeyFingerprint: base.agentKeyFingerprint
        )
        XCTAssertNotEqual(original, TunnelFingerprint(chainID: chainID, ingress: rekeyed, localPort: 1080, remotePort: 1080, mode: .app))
    }

    func testServerArchFromUname() {
        XCTAssertEqual(ServerArch(uname: "x86_64\n"), .amd64)
        XCTAssertEqual(ServerArch(uname: "aarch64"), .arm64)
        XCTAssertNil(ServerArch(uname: "armv7l"))
    }

    func testMihomoAssetNames() {
        let release = MihomoPin.Release(tag: "v1.2.3", assets: [
            .init(name: "mihomo-linux-amd64-v1.2.3.gz", url: URL(string: "https://x/a")!, sha256: nil),
            .init(name: "mihomo-linux-amd64-compatible-v1.2.3.gz", url: URL(string: "https://x/b")!, sha256: "ab"),
            .init(name: "mihomo-linux-arm64-v1.2.3.gz", url: URL(string: "https://x/c")!, sha256: "cd"),
        ])
        XCTAssertEqual(release.asset(for: .amd64)?.name, "mihomo-linux-amd64-compatible-v1.2.3.gz")
        XCTAssertEqual(release.asset(for: .arm64)?.sha256, "cd")
    }

    func testBundleManifestDecodes() throws {
        let json = #"{"rulesd":"v1","api":1,"files":{"amd64":{"file":"rulesd_linux_amd64","sha256":"aa","size":1}}}"#
        let manifest = try JSONDecoder().decode(ComponentStore.BundleManifest.self, from: Data(json.utf8))
        XCTAssertEqual(manifest.files["amd64"]?.file, "rulesd_linux_amd64")
    }

    private func ingress(port: Int = 22, host: String = "203.0.113.5", agent: String? = "SHA256:abc") -> ServerConfig {
        ServerConfig(
            id: UUID(), name: "ingress", host: host, port: port, username: "root", keyID: nil,
            hostKey: "ssh-ed25519 AAAAC3Nza comment", monitoringEnabled: false, monitoringInterval: 10,
            agentKeyFingerprint: agent
        )
    }

    func testTunnelAgentSpecBuildsHelperArgumentsAndPlist() throws {
        let spec = try TunnelAgentSpec(
            ingress: ingress(port: 2222), localPort: 1080, remotePort: 1080, agentSocket: "/tmp/agent.sock",
            executablePath: "/Applications/VPSManager.app/Contents/MacOS/VPSManager"
        )
        XCTAssertEqual(spec.knownHostsLine, "[203.0.113.5]:2222 ssh-ed25519 AAAAC3Nza")
        XCTAssertEqual(spec.programArguments, [
            "/Applications/VPSManager.app/Contents/MacOS/VPSManager",
            TunnelServiceProcess.argument,
            TunnelAgentPaths.config.path(percentEncoded: false),
        ])
        XCTAssertEqual(spec.config.agentSocket, "/tmp/agent.sock")
        XCTAssertEqual(spec.config.port, 2222)

        let data = try spec.plistData(logPath: "/tmp/tunnel.log")
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(plist["Label"] as? String, TunnelAgentPaths.label)
        XCTAssertEqual(plist["ProgramArguments"] as? [String], spec.programArguments)
        XCTAssertEqual(plist["KeepAlive"] as? Bool, true)
        XCTAssertEqual(plist["RunAtLoad"] as? Bool, true)
    }

    func testServiceModeUsesTheAppKeyWithoutAnAgent() throws {
        let keyID = UUID()
        let server = ServerConfig(
            id: UUID(), name: "ingress", host: "203.0.113.5", port: 2222, username: "root", keyID: keyID,
            hostKey: "ssh-ed25519 AAAAC3Nza", monitoringEnabled: false, monitoringInterval: 10, agentKeyFingerprint: nil
        )
        let decision = TunnelStartPolicy.decide(
            requestedService: true, ingress: server, localPort: 1080, remotePort: 1080, agentSocket: nil
        )
        XCTAssertEqual(decision.mode, .service)
        XCTAssertNil(decision.notice)
        let spec = try TunnelAgentSpec(
            ingress: server, localPort: 1080, remotePort: 1080, agentSocket: nil, executablePath: "/tmp/VPSManager"
        )
        XCTAssertEqual(spec.config.keyID, keyID)
        XCTAssertNil(spec.config.agentSocket)
    }

    func testTunnelAgentKnownHostsLineUsesBarePortTwentyTwo() throws {
        let spec = try TunnelAgentSpec(ingress: ingress(), localPort: 1080, remotePort: 1080, agentSocket: "/tmp/agent.sock")
        XCTAssertEqual(spec.knownHostsLine, "203.0.113.5 ssh-ed25519 AAAAC3Nza")
    }

    func testServiceModeStaysOffWhenIngressHasNoLoginKey() {
        let decision = TunnelStartPolicy.decide(
            requestedService: true, ingress: ingress(agent: nil), localPort: 1080, remotePort: 1080, agentSocket: "/tmp/agent.sock"
        )
        XCTAssertEqual(decision.mode, .app)
        XCTAssertEqual(
            decision.notice,
            "Службу включить нельзя: У ingress нет ключа для входа: сначала добавьте сервер в приложение."
        )
    }

    func testServiceModeIsUsedWhenTheIngressAgentKeyAndSocketArePresent() {
        let decision = TunnelStartPolicy.decide(
            requestedService: true, ingress: ingress(), localPort: 1080, remotePort: 1080, agentSocket: "/tmp/agent.sock"
        )
        XCTAssertEqual(decision.mode, .service)
        XCTAssertNil(decision.notice)
    }

    func testAppModeDoesNotRequireAnAgentKey() {
        let decision = TunnelStartPolicy.decide(
            requestedService: false, ingress: ingress(agent: nil), localPort: 1080, remotePort: 1080, agentSocket: nil
        )
        XCTAssertEqual(decision.mode, .app)
        XCTAssertNil(decision.notice)
    }

    func testTunnelAgentRefusesWithoutLoginKeyOrHostKeyOrSocket() {
        XCTAssertThrowsError(try TunnelAgentSpec(ingress: ingress(agent: nil), localPort: 1080, remotePort: 1080, agentSocket: "/tmp/a")) {
            guard case TunnelAgentError.needsLoginKey = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try TunnelAgentSpec(ingress: ingress(), localPort: 1080, remotePort: 1080, agentSocket: nil)) {
            guard case TunnelAgentError.noAgentSocket = $0 else { return XCTFail("\($0)") }
        }
        let noHostKey = ServerConfig(
            id: UUID(), name: "ingress", host: "203.0.113.5", port: 22, username: "root", keyID: nil,
            hostKey: nil, monitoringEnabled: false, monitoringInterval: 10, agentKeyFingerprint: "SHA256:abc"
        )
        XCTAssertThrowsError(try TunnelAgentSpec(ingress: noHostKey, localPort: 1080, remotePort: 1080, agentSocket: "/tmp/a")) {
            guard case TunnelAgentError.noHostKey = $0 else { return XCTFail("\($0)") }
        }
    }

    func testTunnelAgentRejectsOptionLikeHost() {
        XCTAssertThrowsError(try TunnelAgentSpec(ingress: ingress(host: "-oProxyCommand=x"), localPort: 1080, remotePort: 1080, agentSocket: "/tmp/a")) {
            guard case TunnelAgentError.invalidTarget = $0 else { return XCTFail("\($0)") }
        }
    }

    func testChainAlertTrackerFiresOnlyOnTransitions() {
        var tunnel = ChainAlertTracker()
        XCTAssertEqual(tunnel.tunnel(.up), [])
        XCTAssertEqual(tunnel.tunnel(.down("нет ответа")), [.tunnelDown(reason: "нет ответа")])
        XCTAssertEqual(tunnel.tunnel(.down("всё ещё нет")), [])
        XCTAssertEqual(tunnel.tunnel(.up), [.tunnelRestored])
        XCTAssertEqual(tunnel.tunnel(.stopped), [])
        XCTAssertEqual(tunnel.tunnel(.down("после остановки")), [], "a fresh start is a new baseline")

        var links = ChainAlertTracker()
        XCTAssertNil(links.link(name: "egress-1", alive: false), "first reading is a baseline")
        XCTAssertNil(links.link(name: "egress-1", alive: true), "first opposite reading starts debounce")
        XCTAssertEqual(links.link(name: "egress-1", alive: true), .linkRestored(name: "egress-1"))
        XCTAssertNil(links.link(name: "egress-1", alive: false), "first negative reading starts debounce")
        XCTAssertEqual(links.link(name: "egress-1", alive: false), .linkDown(name: "egress-1"))

        var egress = ChainAlertTracker()
        XCTAssertNil(egress.egress(member: "primary", primary: "primary"))
        XCTAssertNil(egress.egress(member: "backup", primary: "primary"))
        XCTAssertEqual(egress.egress(member: "backup", primary: "primary"), .fallbackActive(member: "backup"))
        XCTAssertNil(egress.egress(member: "primary", primary: "primary"))
        XCTAssertEqual(egress.egress(member: "primary", primary: "primary"), .fallbackRestored(member: "primary"))
        XCTAssertNil(egress.egress(member: nil, primary: "primary"))
        // F16: a missing reading between two opposite readings resets the debounce.
        XCTAssertNil(egress.egress(member: "backup", primary: "primary"))
        XCTAssertNil(egress.egress(member: nil, primary: "primary"))
        XCTAssertNil(egress.egress(member: "backup", primary: "primary"), "not consecutive: no alert yet")
        XCTAssertEqual(egress.egress(member: "backup", primary: "primary"), .fallbackActive(member: "backup"))
        var gaps = ChainAlertTracker()
        XCTAssertNil(gaps.link(name: "a", alive: true))
        XCTAssertNil(gaps.link(name: "a", alive: false))
        XCTAssertNil(gaps.link(name: "a", alive: nil), "mihomo has not checked: no reading")
        XCTAssertNil(gaps.link(name: "a", alive: false), "the earlier negative reading no longer counts")
        XCTAssertEqual(gaps.link(name: "a", alive: false), .linkDown(name: "a"))
        XCTAssertTrue(ChainAlert.tunnelRestored.isRecovery)
        XCTAssertFalse(ChainAlert.fallbackActive(member: "backup").isRecovery)
    }

    func testMihomoPinOnlyCoversTheExactTag() throws {
        XCTAssertEqual(MihomoPin.tag, "v1.19.34")
        let amd = try XCTUnwrap(MihomoPin.asset(for: .amd64))
        XCTAssertEqual(amd.sha256, "2763f5b414527f7baf6dc57e3f82f3ab561eedf34bfd7c2f2cde1f7e592efe06")
        XCTAssertEqual(amd.binarySHA256, "5b6644c487e5dffae86b0e0e9bb5cec445579a3a9d03977c09576fee2aeefc01")
        XCTAssertEqual(amd.name, "mihomo-linux-amd64-compatible-v1.19.34.gz")
        XCTAssertEqual(amd.url.host, "github.com")
        XCTAssertEqual(MihomoPin.asset(for: .arm64)?.binarySHA256, "022da41e03ce70641a2f50c485b4f69ade8f1c7aeeece2cf1ec45c614a029441")
    }

    func testCurrentNodeIsDecidedByBinaryDigestNotVersion() throws {
        let rulesd = String(repeating: "a", count: 64)
        let mihomo = String(repeating: "b", count: 64)
        let current = RulesdVersion(
            api: 1, rulesd: "0.3.0", mihomo: "v1.19.34", installed: true, role: "ingress",
            features: nil, rulesdSha256: rulesd, mihomoSha256: mihomo
        )
        XCTAssertTrue(InstallIdentity.isCurrent(current, role: "ingress", rulesdSHA256: rulesd, mihomoSHA256: mihomo))
        let sameVersionOtherBytes = RulesdVersion(
            api: 1, rulesd: "0.3.0", mihomo: "v1.19.34", installed: true, role: "ingress",
            features: nil, rulesdSha256: rulesd, mihomoSha256: String(repeating: "c", count: 64)
        )
        XCTAssertFalse(InstallIdentity.isCurrent(sameVersionOtherBytes, role: "ingress", rulesdSHA256: rulesd, mihomoSHA256: mihomo))
        let legacy = try JSONDecoder().decode(
            RulesdVersion.self,
            from: Data(#"{"api":1,"rulesd":"0.3.0","mihomo":"v1.19.34","installed":true,"role":"ingress"}"#.utf8)
        )
        XCTAssertFalse(InstallIdentity.isCurrent(legacy, role: "ingress", rulesdSHA256: rulesd, mihomoSHA256: mihomo),
                       "older server reports no digest: identity unknown")
    }

    func testTrafficProbeReadsEgressAddressFromTrace() {
        XCTAssertEqual(TrafficProbe.parseIP("fl=1\nip=203.0.113.9\nts=1\n"), "203.0.113.9")
        XCTAssertNil(TrafficProbe.parseIP("fl=1\nts=1\n"))
        XCTAssertNil(TrafficProbe.parseIP("ip=\n"))
    }

    func testListenerOwnerParsingReadsLsofAndLaunchctl() {
        XCTAssertEqual(ListenerInspector.parseLsofPIDs("p123\nf4\np456\nf5\n"), [123, 456])
        XCTAssertEqual(ListenerInspector.parseLsofPIDs(""), [])
        XCTAssertEqual(ListenerInspector.parseLaunchctlPID("gui/501/x = {\n\tstate = running\n\tpid = 4321\n}"), 4321)
        XCTAssertNil(ListenerInspector.parseLaunchctlPID("state = not running"))
    }

    func testTrafficFailureSeparatesChainFromProbeEndpoint() {
        guard case .unreachable(let timeout) = TrafficProbe.failure(for: URLError(.timedOut)) else { return XCTFail("timeout through the chain is unreachable") }
        XCTAssertEqual(timeout, "нет ответа за отведённое время")
        let socks = NSError(domain: kCFErrorDomainCFNetwork as String, code: 310, userInfo: [
            "_kCFStreamErrorDomainKey": 4,
        ])
        guard case .unreachable(let proxy) = TrafficProbe.failure(for: socks) else {
            return XCTFail("a CFNetwork proxy failure is the chain, not the check endpoint")
        }
        XCTAssertEqual(proxy, "локальный SOCKS не пропустил запрос")
        XCTAssertFalse(proxy.contains("kCFErrorDomainCFNetwork"))
        guard case .probeUnavailable = TrafficProbe.failure(for: TrafficProbe.ProbeError.badStatus(503)) else {
            return XCTFail("HTTP error from the check endpoint is probe-unavailable")
        }
    }

    func testRecoveryPlanNamesFinishedAndPendingNodes() {
        let operation = DeployOperation(
            id: UUID(),
            chainID: UUID(),
            startedAt: .now,
            finishedAt: .now,
            status: .failed,
            plannedServers: ["ingress", "egress-a", "egress-b"],
            steps: [
                DeployOperation.Step(server: "egress-a", title: "Установка", state: .done, detail: nil),
                DeployOperation.Step(server: "egress-a", title: RecoveryPlan.applyStep, state: .done, detail: nil),
                DeployOperation.Step(server: "ingress", title: "Установка", state: .done, detail: nil),
                DeployOperation.Step(server: "ingress", title: RecoveryPlan.applyStep, state: .failed, detail: "нет связи"),
            ]
        )
        let text = RecoveryPlan.text(for: operation) ?? ""
        XCTAssertTrue(text.contains("«Применить» на ingress"))
        XCTAssertTrue(text.contains("Полностью обновлены: egress-a"))
        XCTAssertTrue(text.contains("Не обновлялись: egress-b"))
        XCTAssertTrue(text.contains("Сбой при применении"))
    }

    func testRecoveryPlanIsSilentWhenDeployCompletedOrIsStillRunning() {
        let base = DeployOperation(id: UUID(), chainID: UUID(), startedAt: .now, finishedAt: nil, status: .running, plannedServers: ["a"], steps: [])
        XCTAssertNil(RecoveryPlan.text(for: base))
        var done = base
        done.status = .succeeded
        XCTAssertNil(RecoveryPlan.text(for: done))
        var interrupted = base
        interrupted.status = .interrupted
        XCTAssertNotNil(RecoveryPlan.text(for: interrupted))
    }

    func testOperationStoreKeepsNewestAndMarksInterruptedDeploys() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "ops-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = OperationStore(directory: directory, keep: 2)
        for offset in 0..<3 {
            try store.save(DeployOperation(
                id: UUID(),
                chainID: UUID(),
                startedAt: Date(timeIntervalSince1970: TimeInterval(1000 + offset)),
                finishedAt: nil,
                status: offset == 2 ? .running : .succeeded,
                plannedServers: [],
                steps: []
            ))
        }
        store.recoverInterrupted()
        store.prune()
        XCTAssertEqual(store.loadAll().count, 3, "an interrupted deploy is kept until it is reconciled")
        var reconciled = try XCTUnwrap(store.loadAll().first)
        reconciled.reconcileNote = "Сверка: готово."
        try store.save(reconciled)
        store.prune()
        let kept = store.loadAll()
        XCTAssertEqual(kept.count, 2)
        XCTAssertEqual(kept.first?.status, .interrupted)
        XCTAssertEqual(kept.last?.status, .succeeded)
    }

    func testJournalWriteFailureIsVisibleAndOldJournalsStillDecode() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "ops-file-\(UUID().uuidString)")
        try Data("not a directory".utf8).write(to: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = OperationStore(directory: directory)
        let operation = DeployOperation(
            id: UUID(), chainID: UUID(), startedAt: .now, finishedAt: nil, status: .running,
            plannedServers: ["ingress"], steps: []
        )
        XCTAssertThrowsError(try store.save(operation))

        let legacy = """
        {"id":"\(UUID().uuidString)","chainID":"\(UUID().uuidString)","startedAt":"2026-12-28T10:00:00Z",
         "status":"interrupted","plannedServers":["ingress"],
         "steps":[{"server":"ingress","title":"Применить","state":"running"}]}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(DeployOperation.self, from: Data(legacy.utf8))
        XCTAssertNil(decoded.steps.first?.remoteOperationID)
        XCTAssertNil(decoded.reconcileNote)

        var unknown = operation
        unknown.status = .unknown
        unknown.reconcileNote = "Сверка: ingress: healthy."
        let text = RecoveryPlan.text(for: unknown) ?? ""
        XCTAssertTrue(text.contains("успех не подтверждён"))
        XCTAssertTrue(text.contains("ingress: healthy"))
        XCTAssertFalse(text.contains("установка завершена"))
    }

    func testLinkRemovalNeedsALiveAlternativeAndOnlyOurKey() throws {
        let links = [
            NodeStatus.Link(name: "egress-1", host: "192.0.2.2", port: 22, user: "selfvpn-link", localPort: 16001,
                            remotePort: 1080, unit: "active", listening: true, inNode: true, alive: true, delayMS: 10),
            NodeStatus.Link(name: "egress-2", host: "192.0.2.3", port: 22, user: "selfvpn-link", localPort: 16002,
                            remotePort: 1080, unit: "active", listening: true, inNode: true, alive: false, delayMS: 0),
        ]
        XCTAssertEqual(LinkRemoval.liveLink(links, keeping: ["egress-1"]), "egress-1")
        XCTAssertNil(LinkRemoval.liveLink(links, keeping: ["egress-2"]))
        let notApplied = NodeStatus.Link(name: "egress-3", host: "192.0.2.4", port: 22, user: "selfvpn-link", localPort: 16003,
                                         remotePort: 1080, unit: "active", listening: true, inNode: true, alive: nil, delayMS: 0)
        XCTAssertNil(LinkRemoval.liveLink([notApplied], keeping: ["egress-3"]), "mihomo does not know this link before apply")
        XCTAssertTrue(LinkRemoval.ownsManagedKey(authorized: ["egress-2"], linkName: "egress-2"))
        XCTAssertFalse(LinkRemoval.ownsManagedKey(authorized: ["egress-1"], linkName: "egress-2"))

        let directory = FileManager.default.temporaryDirectory.appending(path: "pending-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PendingCleanupStore(url: directory.appending(path: "pending.json"))
        let item = PendingCleanup(linkName: "egress-2", host: "192.0.2.3", port: 22, serverName: "old")
        try store.save([item])
        XCTAssertEqual(store.load(), [item])
    }

    func testReturnedEgressIsNotRevokedByAnOldRecord() {
        let returned = PendingCleanup(linkName: "egress-1", host: "192.0.2.2", port: 22, serverName: "a")
        let renamed = PendingCleanup(linkName: "egress-3", host: "192.0.2.2", port: 22, serverName: "a")
        let gone = PendingCleanup(linkName: "egress-1", host: "192.0.2.9", port: 22, serverName: "b")
        let wanted = [LinkRemoval.Target(linkName: "egress-1", host: "192.0.2.2", port: 22)]
        XCTAssertEqual(LinkRemoval.stillPending([returned, renamed, gone], wanted: wanted), [renamed, gone])
        XCTAssertEqual(LinkRemoval.stillPending([returned], wanted: []), [returned])
    }

    @MainActor
    func testPendingCleanupIsShownAndCanBeForgotten() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "forget-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let pending = PendingCleanupStore(url: directory.appending(path: "pending.json"))
        let item = PendingCleanup(linkName: "egress-1", host: "192.0.2.9", port: 22, serverName: "gone")
        try pending.save([item])
        let deployer = ChainDeployer(
            pool: SSHConnectionPool(keyProvider: { _ in throw SSHError.noKeyConfigured }),
            store: OperationStore(directory: directory.appending(path: "operations")), pending: pending
        )
        XCTAssertEqual(deployer.pendingCleanup, [item])
        deployer.forgetPendingCleanup()
        XCTAssertEqual(deployer.pendingCleanup, [])
        XCTAssertEqual(pending.load(), [])
    }

    func testPendingCleanupTypedLoadKeepsCorruptStateVisible() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "pending-load-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PendingCleanupStore(url: directory.appending(path: "pending.json"))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{bad".utf8).write(to: directory.appending(path: "pending.json"))
        if case .corrupt = store.loadState() {
            // expected
        } else {
            XCTFail("corrupt pending-cleanup file must be reported")
        }
    }

    func testEgressCheckComparesAddressesNotStrings() {
        XCTAssertEqual(TrafficProbe.EgressCheck.evaluate(observed: "203.0.113.10", expected: nil), .unchecked)
        XCTAssertEqual(TrafficProbe.EgressCheck.evaluate(observed: "203.0.113.10", expected: ""), .unchecked)
        XCTAssertEqual(TrafficProbe.EgressCheck.evaluate(observed: "203.0.113.10", expected: "203.0.113.10"), .match)
        XCTAssertEqual(
            TrafficProbe.EgressCheck.evaluate(observed: "2001:DB8:0::1", expected: "2001:db8::1"),
            .match
        )
        XCTAssertEqual(
            TrafficProbe.EgressCheck.evaluate(observed: "198.51.100.7", expected: "203.0.113.10"),
            .mismatch(expected: "203.0.113.10", observed: "198.51.100.7")
        )
    }

    func testExpectedEgressIPValidation() {
        XCTAssertTrue(TrafficProbe.EgressCheck.isValidAddress("203.0.113.10"))
        XCTAssertTrue(TrafficProbe.EgressCheck.isValidAddress("2001:db8::1"))
        XCTAssertFalse(TrafficProbe.EgressCheck.isValidAddress("proxy.example"))
        XCTAssertFalse(TrafficProbe.EgressCheck.isValidAddress("203.0.113.300"))
    }

    func testPendingCountDoesNotInventLegacyUnknownChanges() {
        let unknownPending = RulesDiff(
            pending: true,
            rulesRevision: "r1",
            appliedRulesRevision: "r1",
            nodeChanged: false,
            changesKnown: false,
            `default`: nil,
            added: [],
            removed: [],
            reordered: false,
            secretChanged: nil
        )
        let state = ChainStatusService.NodeState(status: nil, diff: unknownPending, error: nil, checkedAt: .now)
        XCTAssertEqual(ChainStatusService.pendingChanges([UUID(): state]), 0)
    }

    func testOperationStorePruneStopsOnUnreadableFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "ops-corrupt-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = OperationStore(directory: directory, keep: 1)
        try store.save(DeployOperation(
            id: UUID(), chainID: UUID(), startedAt: .now, finishedAt: .now, status: .succeeded, plannedServers: [], steps: []
        ))
        try Data("broken".utf8).write(to: directory.appending(path: "broken.json"))
        let before = (try FileManager.default.contentsOfDirectory(atPath: directory.path)).count
        store.prune()
        let after = (try FileManager.default.contentsOfDirectory(atPath: directory.path)).count
        XCTAssertEqual(before, after, "prune must not delete files while some journals are unreadable")
        XCTAssertFalse(store.loadReport().unreadableFiles.isEmpty)
    }

    func testLinkIdentityIsStableValidAndCollisionSafe() {
        let serverID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let stable = LinkIdentity.stableName(for: serverID)
        XCTAssertEqual(stable, "eg-111111112222333344445555")
        XCTAssertTrue(LinkIdentity.isValid(stable))

        var used = Set([stable])
        let second = LinkIdentity.allocate(serverID: serverID, used: &used)
        XCTAssertNotEqual(second, stable)
        XCTAssertTrue(LinkIdentity.isValid(second))
        XCTAssertTrue(used.contains(second))

        XCTAssertFalse(LinkIdentity.isValid("egress/1"))
        XCTAssertFalse(LinkIdentity.isValid("-egress"))
    }

    func testStatusDecodesRecoveryPendingAndRevokeAnswer() throws {
        let status = """
        {"role":"ingress","mihomo":{"active":true,"controller":true},"links":[],"groups":[],"authorized":[],"recovery_pending":true}
        """
        XCTAssertEqual(try JSONDecoder().decode(NodeStatus.self, from: Data(status.utf8)).recoveryPending, true)
        let old = """
        {"role":"ingress","mihomo":{"active":true,"controller":true},"links":[],"groups":[],"authorized":[]}
        """
        XCTAssertNil(try JSONDecoder().decode(NodeStatus.self, from: Data(old.utf8)).recoveryPending)
        let interrupted = """
        {"role":"ingress","mihomo":{"active":true,"controller":true},"links":[],"groups":[],"authorized":[],"install_pending":true}
        """
        XCTAssertEqual(try JSONDecoder().decode(NodeStatus.self, from: Data(interrupted.utf8)).installPending, true)
        XCTAssertNil(try JSONDecoder().decode(NodeStatus.self, from: Data(old.utf8)).installPending)

        let revoked = try JSONDecoder().decode(LinkRevoked.self, from: Data("""
        {"name":"a","changed":true,"key_removed":true,"sessions_dropped":false,"sessions_remaining":"unknown","sessions_drop_reason":"other_links_authorized"}
        """.utf8))
        XCTAssertTrue(revoked.summary.contains("могли остаться"))
        let legacy = try JSONDecoder().decode(LinkRevoked.self, from: Data(#"{"name":"a","changed":true,"sessions_dropped":true}"#.utf8))
        let notDropped = try JSONDecoder().decode(LinkRevoked.self, from: Data("""
        {"name":"a","changed":true,"key_removed":true,"sessions_dropped":false,"sessions_remaining":"unknown","sessions_drop_reason":"pkill_failed"}
        """.utf8))
        XCTAssertFalse(notDropped.summary.contains("другие связи"), notDropped.summary)
        XCTAssertTrue(legacy.keyRemoved)
        XCTAssertTrue(legacy.summary.contains("оборваны"))
    }

    func testHardeningReportMessageCarriesMatchWarning() {
        let line = "OK passwordauthentication=no kbdinteractiveauthentication=no permitrootlogin=n/a backup=/etc/ssh/sshd_config.vpsmanager-1.bak mode=dropin op=x warning_match=Match User deploy => passwordauthentication=yes"
        let report = PasswordAuthHardening.parseReport(line)
        XCTAssertEqual(report.matchWarning, "Match User deploy => passwordauthentication=yes")
        XCTAssertTrue(report.message.contains("пароль остаётся разрешён"))
        XCTAssertNil(PasswordAuthHardening.parseReport(String(line.split(separator: " warning_match")[0])).matchWarning)
    }

    func testBulkParseUnderstandsPlainListsAndSurgeLines() {
        let text = """
        # comment
        example.com, *.cdn.example.net; sub.example.org
        203.0.113.7
        203.0.113.0/24 2001:db8::1
        https://user@shop.example.com:8443/path
        DOMAIN,api.example.com,Proxy
        IP-CIDR,198.51.100.0/25,DIRECT,no-resolve
        bad!!value
        example.com
        cdn.example.org:443
        GEOIP,CN,DIRECT
        """
        let existing = [RoutingRule(match: .domainSuffix, value: "sub.example.org", outbound: "direct")]
        let result = RuleInput.parseBulk(text, defaultMatch: .domainSuffix, target: "egress", existing: existing)
        XCTAssertEqual(result.rules.map(\.value), [
            "example.com", "cdn.example.net", "203.0.113.7/32", "203.0.113.0/24", "2001:db8::1/128",
            "shop.example.com", "api.example.com", "198.51.100.0/25", "cdn.example.org",
        ])
        XCTAssertEqual(result.rules.map(\.match), [
            .domainSuffix, .domainSuffix, .ipCIDR, .ipCIDR, .ipCIDR, .domainSuffix, .domain, .ipCIDR, .domainSuffix,
        ])
        XCTAssertTrue(result.rules.allSatisfy { $0.outbound == "egress" })
        XCTAssertEqual(result.skipped.map(\.line), ["sub.example.org", "bad!!value", "example.com", "GEOIP,CN,DIRECT"])
        XCTAssertEqual(result.skipped.first?.reason, "уже есть")
        XCTAssertEqual(result.skipped.last?.reason, "тип правила не поддерживается")
        XCTAssertEqual(result.rules.last?.value, "cdn.example.org")

        let exact = RuleInput.parseBulk("example.com", defaultMatch: .domain, target: "direct", existing: [])
        XCTAssertEqual(exact.rules.first?.match, .domain)
    }
}
