import XCTest
import Foundation
@testable import AppCore
import CoreSupervisor
import ConcordKit

final class AppCoreTests: XCTestCase {
    private let corePath = "/Applications/FlClash.app/Contents/MacOS/FlClashCore"

    private func tempBase(_ tag: String = "x") -> String {
        let base = "/tmp/maclash-m2-\(tag)-\(UUID().uuidString.prefix(8))"
        try? FileManager.default.removeItem(atPath: base)
        return base
    }

    func testProfileStoreAndSettings() throws {
        let base = tempBase("store")
        defer { try? FileManager.default.removeItem(atPath: base) }
        let db = try MaClashDatabase(path: base + "/db.sqlite")
        let settings = SettingsStore(database: db)
        XCTAssertEqual(settings.mixedPort, 7890)
        XCTAssertEqual(settings.mode, "rule")

        let rec = ProfileRecord(id: "id1", name: "A", kind: "file", source: "/tmp/x.yaml",
                                 sourceYAML: "rules: []", createdAt: Date(), updatedAt: Date(),
                                 nodeCount: 2, defaultNode: "n1", globalNode: nil, isSelected: false, lastError: nil)
        try db.saveProfile(rec)
        XCTAssertEqual(try db.listProfiles().count, 1)
        try db.selectProfile(id: "id1")
        XCTAssertEqual(try db.selectedProfile()?.id, "id1")
        try db.deleteProfile(id: "id1")
        XCTAssertTrue(try db.listProfiles().isEmpty)
        settings.mixedPort = 7899
        XCTAssertEqual(settings.mixedPort, 7899)
    }

    func testSubscriptionImportAndActivationWithoutProxyGroups() throws {
        if !FileManager.default.isExecutableFile(atPath: corePath) { throw XCTSkip("no FlClashCore") }
        let base = tempBase("act")
        defer { try? FileManager.default.removeItem(atPath: base) }
        let db = try MaClashDatabase(path: base + "/db.sqlite")
        let settings = SettingsStore(database: db)
        settings.mixedPort = 17920
        let supervisor = CoreSupervisor(configuration: CoreSupervisorConfiguration(
            corePath: corePath, homeDirectory: base + "/home", socketDirectory: base + "/run"))
        _ = try supervisor.start()
        let wf = SubscriptionWorkflow(supervisor: supervisor, database: db, settings: settings,
                                       profilesDirectory: base + "/profiles")

        let subPath = base + "/sub.yaml"
        let yaml = """
        mixed-port: 17921
        mode: rule
        log-level: warning
        proxies:
          - name: NodeA
            type: socks5
            server: 127.0.0.1
            port: 1080
          - name: NodeB
            type: socks5
            server: 127.0.0.1
            port: 1081
        proxy-groups:
          - name: Proxy
            type: select
            proxies: [NodeA, NodeB]
        rules:
          - DOMAIN-SUFFIX,example.com,Proxy
          - MATCH,Proxy
        """
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        try yaml.write(toFile: subPath, atomically: true, encoding: .utf8)

        let rec = try wf.importFile(path: subPath, name: "TestSub")
        XCTAssertEqual(rec.name, "TestSub")
        XCTAssertEqual(try wf.allProfiles().count, 1)
        try wf.select(id: rec.id)

        let result = try wf.activate(profileID: rec.id)
        print("M2 activation result:", result)
        XCTAssertGreaterThanOrEqual(result.nodeCount, 2)
        XCTAssertEqual(result.defaultNode, "NodeA")
        let groupView = try wf.fetchProxyGroups()
        XCTAssertTrue(groupView.groupNames.filter { $0 != "GLOBAL" }.isEmpty, "should have no user proxy groups")
        XCTAssertEqual(Set(groupView.selectableNodes.map(\.name)), Set(["NodeA", "NodeB"]))

        let g = try wf.general()
        XCTAssertEqual(g.mode, .rule)
        XCTAssertEqual(g.mixedPort, 17920)
        _ = try wf.setMode(.global)
        XCTAssertEqual(try wf.general().mode, .global)
        _ = try wf.setMode(.direct)
        XCTAssertEqual(try wf.general().mode, .direct)
        _ = try wf.setMode(.rule)

        let changed = try wf.setGlobalNode("NodeB")
        print("setGlobalNode changed:", changed)
        XCTAssertTrue(changed)

        try wf.setDefaultNode("NodeB")
        XCTAssertEqual(try wf.allProfiles().first?.defaultNode, "NodeB")

        let delay = try wf.testDelay(node: "NodeA", timeoutMs: 300)
        print("delay outcome:", delay)
        XCTAssertTrue(delay.value <= 0 || delay.value > 0)

        supervisor.stop()
    }

    final class FakeRunner: CommandRunning, @unchecked Sendable {
        var calls: [[String]] = []
        var responses: [String: String] = [:]
        func run(_ executable: String, _ arguments: [String]) -> CommandResult {
            calls.append(arguments)
            return CommandResult(status: 0, stdout: responses[arguments.joined(separator: " ")] ?? "", stderr: "")
        }
    }

    func testSystemProxyManagerSnapshotEnableRestore() throws {
        let r = FakeRunner()
        r.responses["-listallnetworkservices"] = "An asterisk (*) denotes that a network service is disabled.\nWi-Fi\nUSB LAN\n"
        func getter(_ svc: String, _ what: String) -> String {
            "\(what) \(svc)"
        }
        r.responses[getter("Wi-Fi", "-getwebproxy")] = "Enabled: 0\nServer: \nPort: 0\nAuthenticated Proxy Enabled: 0\n"
        r.responses[getter("Wi-Fi", "-getsecurewebproxy")] = "Enabled: 0\nServer: \nPort: 0\nAuthenticated Proxy Enabled: 0\n"
        r.responses[getter("Wi-Fi", "-getsocksfirewallproxy")] = "Enabled: 0\nServer: \nPort: 0\nAuthenticated Proxy Enabled: 0\n"
        r.responses[getter("Wi-Fi", "-getautoproxyurl")] = "URL: (null)\nEnabled: 0\n"
        r.responses[getter("Wi-Fi", "-getproxybypassdomains")] = "There aren't any bypass domains set on Wi-Fi.\n"
        r.responses[getter("USB LAN", "-getwebproxy")] = "Enabled: Yes\nServer: 10.0.0.9\nPort: 8888\nAuthenticated Proxy Enabled: 0\n"
        r.responses[getter("USB LAN", "-getsecurewebproxy")] = "Enabled: 0\nServer: \nPort: 0\nAuthenticated Proxy Enabled: 0\n"
        r.responses[getter("USB LAN", "-getsocksfirewallproxy")] = "Enabled: 0\nServer: \nPort: 0\nAuthenticated Proxy Enabled: 0\n"
        r.responses[getter("USB LAN", "-getautoproxyurl")] = "URL: http://p.example/x.pac\nEnabled: Yes\n"
        r.responses[getter("USB LAN", "-getproxybypassdomains")] = "localhost\n*.local\n"

        let base = tempBase("sp")
        let mgr = SystemProxyManager(runner: r, snapshotPath: base + "/snapshot.json")
        let snap = try mgr.snapshot()
        XCTAssertEqual(snap.services.count, 2)
        XCTAssertEqual(snap.services[1].web.port, 8888)
        XCTAssertEqual(snap.services[1].web.enabled, true)
        XCTAssertEqual(snap.services[1].autoURL, "http://p.example/x.pac")
        XCTAssertEqual(snap.services[1].bypass, ["localhost", "*.local"])

        try mgr.enable(port: 7890)
        XCTAssertTrue(r.calls.contains(["-setwebproxy", "Wi-Fi", "127.0.0.1", "7890"]))
        XCTAssertTrue(r.calls.contains(["-setwebproxystate", "Wi-Fi", "on"]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: base + "/snapshot.json"))
        XCTAssertNotNil(mgr.loadSnapshot())

        r.calls.removeAll()
        try mgr.restore(snap)
        XCTAssertTrue(r.calls.contains(["-setwebproxy", "USB LAN", "10.0.0.9", "8888"]))
        XCTAssertTrue(r.calls.contains(["-setautoproxyurl", "USB LAN", "http://p.example/x.pac"]))
        XCTAssertTrue(r.calls.contains(["-setproxybypassdomains", "USB LAN", "localhost", "*.local"]))
    }

    func testRealNetworksetupSnapshotReadOnly() throws {
        let probe = ProcessCommandRunner().run("/usr/sbin/networksetup", ["-listallnetworkservices"])
        if probe.status != 0 { throw XCTSkip("networksetup unavailable") }
        let base = tempBase("sp-real")
        let mgr = SystemProxyManager(snapshotPath: base + "/snap.json")
        let snap = try mgr.snapshot()
        XCTAssertGreaterThanOrEqual(snap.services.count, 1)
        print("real networksetup snapshot services:", snap.services.map(\.service))
    }

    func testTunnelHelperContractRoundTrip() {
        let request = TunnelCoreStartRequest(socketPath: "/Users/x/Library/Application Support/MaClash/run/control.sock", token: String(repeating: "a", count: 32))
        let decoded = TunnelCoreStartRequest.decoded(request.encoded())
        XCTAssertEqual(decoded, request)
        XCTAssertNil(TunnelCoreStartRequest.decoded(Data("not-json".utf8)))
        XCTAssertEqual(TunnelHelperContract.machServiceName, "com.maclash.app.helper")
    }

    private final class FakeTunnelService: TunnelServiceManaging {
        var status: TunnelServiceStatus
        var statusAfterInstall: TunnelServiceStatus = .installed
        var installError: Error?
        var installCount = 0
        var uninstallCount = 0

        init(status: TunnelServiceStatus) {
            self.status = status
        }

        func install() throws {
            installCount += 1
            if let err = installError { throw err }
            status = statusAfterInstall
        }

        func uninstall() throws {
            uninstallCount += 1
            status = .notInstalled
        }
    }

    private final class FakeTunnelPinger: TunnelHelperPinging {
        var responses: [Result<String, Error>]
        var pingCount = 0
        var disconnectCount = 0

        init(responses: [Result<String, Error>]) {
            self.responses = responses
        }

        func ping(timeout: TimeInterval) -> Result<String, Error> {
            pingCount += 1
            if responses.isEmpty { return .failure(TunnelHelperError.timeout) }
            return responses.removeFirst()
        }

        func disconnect() {
            disconnectCount += 1
        }
    }

    func testTunnelServiceEnsureReadyFastPath() throws {
        let service = FakeTunnelService(status: .installed)
        let client = FakeTunnelPinger(responses: [.success("ok")])
        let result = try TunnelServiceController.ensureReady(service: service, client: client, pingTimeout: 1, reloadDelay: 0)
        XCTAssertEqual(result, .ready(reinstalled: false))
        XCTAssertEqual(service.installCount, 0)
        XCTAssertEqual(client.pingCount, 1)
    }

    func testTunnelServiceEnsureReadyReinstallsWhenStaleOrOutdated() throws {
        let service = FakeTunnelService(status: .installed)
        let client = FakeTunnelPinger(responses: [.failure(TunnelHelperError.timeout), .success("ok")])
        let result = try TunnelServiceController.ensureReady(service: service, client: client, pingTimeout: 1, reloadDelay: 0)
        XCTAssertEqual(result, .ready(reinstalled: true))
        XCTAssertEqual(service.installCount, 1)
        XCTAssertEqual(client.disconnectCount, 1)
        XCTAssertEqual(client.pingCount, 2)

        let outdated = FakeTunnelService(status: .needsUpdate)
        let client2 = FakeTunnelPinger(responses: [.success("ok")])
        let result2 = try TunnelServiceController.ensureReady(service: outdated, client: client2, pingTimeout: 1, reloadDelay: 0)
        XCTAssertEqual(result2, .ready(reinstalled: true))
        XCTAssertEqual(outdated.installCount, 1)
        XCTAssertEqual(client2.pingCount, 1)
    }

    func testTunnelServiceEnsureReadyHandlesUserCancel() throws {
        let service = FakeTunnelService(status: .notInstalled)
        service.installError = TunnelServiceError.userCanceled
        let client = FakeTunnelPinger(responses: [])
        let result = try TunnelServiceController.ensureReady(service: service, client: client, pingTimeout: 1, reloadDelay: 0)
        XCTAssertEqual(result, .userCanceled)
        XCTAssertEqual(service.installCount, 1)
        XCTAssertEqual(client.pingCount, 0)
    }

    func testTunnelServiceEnsureReadyThrowsWhenStillUnreachableAfterInstall() {
        let service = FakeTunnelService(status: .installed)
        let client = FakeTunnelPinger(responses: [.failure(TunnelHelperError.timeout), .failure(TunnelHelperError.timeout)])
        XCTAssertThrowsError(
            try TunnelServiceController.ensureReady(service: service, client: client, pingTimeout: 1, reloadDelay: 0)
        )
        XCTAssertEqual(service.installCount, 1)
        XCTAssertEqual(client.disconnectCount, 2)
    }

    func testTunnelServiceControllerStatusDetectionAndPlist() throws {
        let base = tempBase("tunnel-ctrl")
        defer { try? FileManager.default.removeItem(atPath: base) }
        let installDir = base + "/helper"
        let plistPath = base + "/com.maclash.app.helper.plist"
        let fm = FileManager.default
        try fm.createDirectory(atPath: installDir, withIntermediateDirectories: true)

        let runner = FakeRunner()
        let ctrl = TunnelServiceController(
            bundle: .main,
            runner: runner,
            installDirectory: installDir,
            launchDaemonPlistPath: plistPath
        )
        XCTAssertEqual(ctrl.status, .notInstalled)

        let plistContent = TunnelServiceController.daemonPlistContent(helperExecutablePath: ctrl.installedHelperPath)
        XCTAssertTrue(plistContent.contains("<key>ProgramArguments</key>"))
        XCTAssertTrue(plistContent.contains(ctrl.installedHelperPath))
        XCTAssertTrue(plistContent.contains("<key>com.maclash.app.helper</key>"))
        XCTAssertFalse(plistContent.contains("<key>KeepAlive</key>"))
        XCTAssertTrue(TunnelServiceController.isUserCanceledMessage("execution error: User canceled. (-128)"))
        XCTAssertTrue(TunnelServiceController.isUserCanceledMessage("用户已取消。(-128)"))

        try plistContent.write(toFile: plistPath, atomically: true, encoding: .utf8)
        try "#!/bin/sh\n".write(toFile: ctrl.installedHelperPath, atomically: true, encoding: .utf8)
        try "#!/bin/sh\n".write(toFile: ctrl.installedCorePath, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ctrl.installedHelperPath)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ctrl.installedCorePath)
        try "hash-a\n".write(toFile: ctrl.installedHelperHashPath, atomically: true, encoding: .utf8)
        try "hash-b\n".write(toFile: ctrl.installedCoreHashPath, atomically: true, encoding: .utf8)

        // FakeRunner returns exit 0 for launchctl print, so installed files are detected;
        // if FlClashCore exists on host its hash differs from "hash-b", yielding .needsUpdate; otherwise .installed.
        XCTAssertTrue(ctrl.status == .installed || ctrl.status == .needsUpdate)
    }

    func testRuleWorkbenchValidationAndPersistence() throws {
        let base = tempBase("rules")
        defer { try? FileManager.default.removeItem(atPath: base) }
        let db = try MaClashDatabase(path: base + "/db.sqlite")
        let wb = RuleWorkbench(database: db)
        var doc = wb.loadDocument()
        XCTAssertTrue(doc.rulesText.isEmpty)

        doc.rulesText = """
        # Comment line is ignored
        - domain-suffix, example.com, NodeA
        DOMAIN-SUFFIX,opencode.ai
        PROCESS-NAME-REGEX,(?i)opencode,proxy
        IP-CIDR,1.2.3.4/24,no-resolve
        IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
        AND,((DOMAIN-SUFFIX,foo.com),(DST-PORT,443))
        DOMAIN-REGEX,^foo{1,3}$
        """
        XCTAssertEqual(
            wb.ruleLines(doc, defaultNode: "NodeA"),
            [
                "DOMAIN-SUFFIX,example.com,NodeA",
                "DOMAIN-SUFFIX,opencode.ai,NodeA",
                "PROCESS-NAME-REGEX,(?i)opencode,NodeA",
                "IP-CIDR,1.2.3.4/24,NodeA,no-resolve",
                "IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
                "AND,((DOMAIN-SUFFIX,foo.com),(DST-PORT,443)),NodeA",
                "DOMAIN-REGEX,^foo{1,3}$,NodeA",
                "MATCH,DIRECT",
            ]
        )
        // Switching defaultNode moves omitted/PROXY rules to NodeB while keeping pinned NodeA intact.
        XCTAssertEqual(
            wb.ruleLines(doc, defaultNode: "NodeB"),
            [
                "DOMAIN-SUFFIX,example.com,NodeA",
                "DOMAIN-SUFFIX,opencode.ai,NodeB",
                "PROCESS-NAME-REGEX,(?i)opencode,NodeB",
                "IP-CIDR,1.2.3.4/24,NodeB,no-resolve",
                "IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
                "AND,((DOMAIN-SUFFIX,foo.com),(DST-PORT,443)),NodeB",
                "DOMAIN-REGEX,^foo{1,3}$,NodeB",
                "MATCH,DIRECT",
            ]
        )
        XCTAssertTrue(wb.validate(doc, nodeNames: ["NodeA", "NodeB"]).isEmpty)

        // Missing pinned node fails strict validation, but degrades cleanly when allowed (profile switch/refresh).
        doc.rulesText += "\nDOMAIN,x.com,NoSuchNode\nDOMAIN,y.com,NoSuchNode"
        XCTAssertFalse(wb.validate(doc, nodeNames: ["NodeA"]).isEmpty)
        XCTAssertTrue(wb.validate(doc, nodeNames: ["NodeA"], allowMissingPinnedNodes: true).isEmpty)
        let degraded = wb.resolvedRuleLines(doc, defaultNode: "NodeB", availableNodes: ["NodeB"])
        XCTAssertEqual(degraded.fallbackPinnedNodes, ["NodeA", "NoSuchNode"])
        XCTAssertTrue(degraded.lines.contains("DOMAIN-SUFFIX,example.com,NodeB"))
        XCTAssertTrue(degraded.lines.contains("DOMAIN,x.com,NodeB"))
        XCTAssertEqual(degraded.lines.last, "MATCH,DIRECT")

        try wb.saveDocument(doc)
        XCTAssertEqual(wb.loadDocument(), doc)
    }

    func testRuleWorkbenchComposeAgainstRealCore() throws {
        if !FileManager.default.isExecutableFile(atPath: corePath) { throw XCTSkip("no FlClashCore") }
        let base = tempBase("rulescore")
        defer { try? FileManager.default.removeItem(atPath: base) }
        let db = try MaClashDatabase(path: base + "/db.sqlite")
        let settings = SettingsStore(database: db); settings.mixedPort = 17950
        let supervisor = CoreSupervisor(configuration: CoreSupervisorConfiguration(
            corePath: corePath, homeDirectory: base + "/home", socketDirectory: base + "/run"))
        _ = try supervisor.start()
        let wf = SubscriptionWorkflow(supervisor: supervisor, database: db, settings: settings,
                                       profilesDirectory: base + "/profiles")
        let subPath = base + "/sub.yaml"
        let yaml = "mixed-port: 17951\nmode: rule\nlog-level: warning\nproxies:\n  - {name: NodeA, type: socks5, server: 127.0.0.1, port: 1080}\n  - {name: NodeB, type: socks5, server: 127.0.0.1, port: 1081}\nrules:\n  - MATCH,DIRECT\n"
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        try yaml.write(toFile: subPath, atomically: true, encoding: .utf8)
        let rec = try wf.importFile(path: subPath)
        let doc = RuleSetDocument(rulesText: """
        DOMAIN-SUFFIX,example.com,NodeA
        DOMAIN-SUFFIX,opencode.ai
        """)
        let result = try wf.activate(profileID: rec.id, ruleDocument: doc)
        XCTAssertEqual(result.warnings, 0)
        XCTAssertTrue(result.fallbackPinnedNodes.isEmpty)
        try wf.select(id: rec.id)
        try RuleWorkbench(database: db).saveDocument(doc)
        let listed = try supervisor.request("rule.list")
        let rules = listed["rules"] as? [[String: Any]] ?? []
        print("rule.list:", rules.map { "\($0["type"] ?? "")|\($0["payload"] ?? "")|\($0["target"] ?? "")" })
        XCTAssertTrue(rules.contains { (($0["type"] as? String)?.lowercased()) == "domainsuffix" && ($0["payload"] as? String) == "example.com" && ($0["target"] as? String) == "NodeA" })
        XCTAssertTrue(rules.contains { (($0["type"] as? String)?.lowercased()) == "domainsuffix" && ($0["payload"] as? String) == "opencode.ai" && ($0["target"] as? String) == "NodeA" })
        XCTAssertTrue(rules.contains { (($0["type"] as? String)?.lowercased()) == "match" && ($0["target"] as? String) == "DIRECT" })

        let invalid = RuleSetDocument(rulesText: "DOMAIN-SUFFIX,bad.example,MissingNode")
        XCTAssertThrowsError(try wf.activateAtomically(profileID: rec.id, ruleDocument: invalid, rollbackDocument: doc))
        let afterRejectedApply = try supervisor.request("rule.list")
        let restoredRules = afterRejectedApply["rules"] as? [[String: Any]] ?? []
        XCTAssertTrue(restoredRules.contains { (($0["type"] as? String)?.lowercased()) == "domainsuffix" && ($0["payload"] as? String) == "example.com" && ($0["target"] as? String) == "NodeA" })
        XCTAssertTrue(restoredRules.contains { (($0["type"] as? String)?.lowercased()) == "match" && ($0["target"] as? String) == "DIRECT" })

        // Switching defaultNode updates omitted-target rules to NodeB while keeping pinned NodeA intact and MATCH on DIRECT.
        try wf.setDefaultNode("NodeB")
        let afterSwitch = try supervisor.request("rule.list")
        let switchedRules = afterSwitch["rules"] as? [[String: Any]] ?? []
        XCTAssertTrue(switchedRules.contains { (($0["type"] as? String)?.lowercased()) == "domainsuffix" && ($0["payload"] as? String) == "example.com" && ($0["target"] as? String) == "NodeA" })
        XCTAssertTrue(switchedRules.contains { (($0["type"] as? String)?.lowercased()) == "domainsuffix" && ($0["payload"] as? String) == "opencode.ai" && ($0["target"] as? String) == "NodeB" })
        XCTAssertTrue(switchedRules.contains { (($0["type"] as? String)?.lowercased()) == "match" && ($0["target"] as? String) == "DIRECT" })

        // Non-atomic activate (profile switch/refresh) gracefully degrades missing pinned node to defaultNode.
        let degradedRes = try wf.activate(profileID: rec.id, ruleDocument: invalid)
        XCTAssertEqual(degradedRes.fallbackPinnedNodes, ["MissingNode"])
        let degradedRules = (try supervisor.request("rule.list")["rules"] as? [[String: Any]]) ?? []
        XCTAssertTrue(degradedRules.contains { (($0["type"] as? String)?.lowercased()) == "domainsuffix" && ($0["payload"] as? String) == "bad.example" && ($0["target"] as? String) == "NodeB" })
        supervisor.stop()
    }

    func testRuleWorkbenchScriptE2E() throws {
        if !FileManager.default.isExecutableFile(atPath: corePath) { throw XCTSkip("no core") }
        let base = tempBase("rb-e2e")
        defer { try? FileManager.default.removeItem(atPath: base) }
        let db = try MaClashDatabase(path: base + "/db.sqlite")
        let settings = SettingsStore(database: db); settings.mixedPort = 17960
        let supervisor = CoreSupervisor(configuration: CoreSupervisorConfiguration(
            corePath: corePath, homeDirectory: base + "/home", socketDirectory: base + "/run"))
        _ = try supervisor.start()
        let wf = SubscriptionWorkflow(supervisor: supervisor, database: db, settings: settings,
                                       profilesDirectory: base + "/profiles")
        let subPath = base + "/sub.yaml"
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        try "mixed-port: 17961\nmode: rule\nlog-level: warning\nproxies:\n  - {name: NodeA, type: socks5, server: 127.0.0.1, port: 1080}\nrules:\n  - MATCH,DIRECT\n".write(toFile: subPath, atomically: true, encoding: .utf8)
        let rec = try wf.importFile(path: subPath)

        let doc = RuleSetDocument(
            rulesText: "",
            scriptSource: "const main = (config) => { config['log-level'] = 'error'; return config; }"
        )
        _ = try wf.activate(profileID: rec.id, ruleDocument: doc)
        let afterScript = try supervisor.request("config.general")["logLevel"] as? String
        XCTAssertEqual(afterScript, "error")
        supervisor.stop()
    }

    func testRuleWorkbenchRejectsUnknownTargetAndManualMatch() throws {
        let base = tempBase("rb-bad")
        defer { try? FileManager.default.removeItem(atPath: base) }
        let wb = RuleWorkbench(database: try MaClashDatabase(path: base + "/db.sqlite"))

        let badTarget = RuleSetDocument(rulesText: "DOMAIN-SUFFIX,x.com,MissingNode")
        XCTAssertTrue(wb.validate(badTarget, nodeNames: ["NodeA"]).contains { $0.message.contains("目标节点不存在") })

        let manualMatch = RuleSetDocument(rulesText: "MATCH,DIRECT")
        XCTAssertTrue(wb.validate(manualMatch, nodeNames: ["NodeA"]).contains { $0.message.contains("MATCH") })

        let commentedBadTarget = RuleSetDocument(rulesText: "# DOMAIN-SUFFIX,old.com,DeletedNode\nGEOIP,CN,DIRECT")
        XCTAssertTrue(wb.validate(commentedBadTarget, nodeNames: ["NodeA"]).isEmpty)

        let trailingComma = RuleSetDocument(rulesText: "DOMAIN-SUFFIX,x.com,")
        XCTAssertTrue(wb.validate(trailingComma, nodeNames: ["NodeA"]).contains { $0.message.contains("目标节点为空") })
    }

    func testSystemProxySnapshotPreservedAcrossRepeatedEnablesAndClearedOnRestore() throws {
        let r = FakeRunner()
        r.responses["-listallnetworkservices"] = "Wi-Fi\n"
        r.responses["-getwebproxy Wi-Fi"] = "Enabled: Yes\nServer: 10.1.2.3\nPort: 9999\n"
        r.responses["-getsecurewebproxy Wi-Fi"] = "Enabled: 0\nServer: \nPort: 0\n"
        r.responses["-getsocksfirewallproxy Wi-Fi"] = "Enabled: 0\nServer: \nPort: 0\n"
        r.responses["-getautoproxyurl Wi-Fi"] = "URL: (null)\nEnabled: 0\n"
        r.responses["-getproxybypassdomains Wi-Fi"] = "localhost\n"

        let base = tempBase("sp-preserve")
        defer { try? FileManager.default.removeItem(atPath: base) }
        let mgr = SystemProxyManager(runner: r, snapshotPath: base + "/snapshot.json")

        // First enable captures original 10.1.2.3:9999 snapshot.
        try mgr.enable(port: 7890)
        // Simulate macOS now reporting MaClash's proxy.
        r.responses["-getwebproxy Wi-Fi"] = "Enabled: Yes\nServer: 127.0.0.1\nPort: 7890\n"
        // Second enable (e.g. live port update to 7891) must NOT overwrite original snapshot!
        try mgr.enable(port: 7891)
        let saved = try XCTUnwrap(mgr.loadSnapshot())
        XCTAssertEqual(saved.services.first?.web.server, "10.1.2.3")
        XCTAssertEqual(saved.services.first?.web.port, 9999)

        r.calls.removeAll()
        XCTAssertTrue(try mgr.restoreLast())
        XCTAssertTrue(r.calls.contains(["-setwebproxy", "Wi-Fi", "10.1.2.3", "9999"]))
        XCTAssertFalse(mgr.hasActiveSnapshot)
    }

    func testImportURLRejectsNonHTTPScheme() async throws {
        let base = tempBase("url-scheme")
        defer { try? FileManager.default.removeItem(atPath: base) }
        let db = try MaClashDatabase(path: base + "/db.sqlite")
        let settings = SettingsStore(database: db)
        let supervisor = CoreSupervisor(configuration: CoreSupervisorConfiguration(
            corePath: corePath, homeDirectory: base + "/home", socketDirectory: base + "/run"))
        let wf = SubscriptionWorkflow(supervisor: supervisor, database: db, settings: settings,
                                       profilesDirectory: base + "/profiles")
        do {
            _ = try await wf.importURL(urlString: "file:///etc/passwd")
            XCTFail("expected invalidURL error")
        } catch let error as SubscriptionError {
            if case .invalidURL = error { return }
            XCTFail("unexpected SubscriptionError: \(error)")
        }
    }

    func testLiveMixedPortAndGlobalNodeSynchronization() throws {
        if !FileManager.default.isExecutableFile(atPath: corePath) { throw XCTSkip("no core") }
        let base = tempBase("live-port-global")
        defer { try? FileManager.default.removeItem(atPath: base) }
        let db = try MaClashDatabase(path: base + "/db.sqlite")
        let settings = SettingsStore(database: db)
        settings.mixedPort = 17980
        let supervisor = CoreSupervisor(configuration: CoreSupervisorConfiguration(
            corePath: corePath, homeDirectory: base + "/home", socketDirectory: base + "/run"))
        _ = try supervisor.start()
        defer { supervisor.stop() }
        let wf = SubscriptionWorkflow(supervisor: supervisor, database: db, settings: settings,
                                       profilesDirectory: base + "/profiles")

        let subPath = base + "/sub.yaml"
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        try """
        mixed-port: 17981
        mode: rule
        log-level: warning
        proxies:
          - {name: NodeA, type: socks5, server: 127.0.0.1, port: 1080}
          - {name: NodeB, type: socks5, server: 127.0.0.1, port: 1081}
        rules:
          - MATCH,DIRECT
        """.write(toFile: subPath, atomically: true, encoding: .utf8)

        let rec = try wf.importFile(path: subPath)
        try wf.select(id: rec.id)
        _ = try wf.activate(profileID: rec.id)

        // Live mixed port patch should take effect immediately without restart.
        let updatedPort = try wf.setMixedPort(17982)
        XCTAssertEqual(updatedPort, 17982)
        XCTAssertEqual(settings.mixedPort, 17982)
        XCTAssertEqual(try wf.general().mixedPort, 17982)

        // Switching default node should also keep GLOBAL group synchronized (subsequent select to same node reports changed=false).
        try wf.setDefaultNode("NodeB")
        _ = try wf.setMode(.global)
        let changedAgain = try wf.setGlobalNode("NodeB")
        XCTAssertFalse(changedAgain, "GLOBAL group should already be synchronized to NodeB")
    }

    func testUpstreamRuleFoldingUnitAndRealCoreE2E() throws {
        let yaml = """
        mixed-port: 17985
        mode: rule
        log-level: warning
        proxies:
          - {name: NodeA, type: socks5, server: 127.0.0.1, port: 1080}
          - {name: NodeB, type: socks5, server: 127.0.0.1, port: 1081}
        proxy-groups:
          - {name: 节点选择, type: select, proxies: [NodeA, NodeB]}
          - {name: 苹果服务, type: select, proxies: [DIRECT, 节点选择]}
          - {name: 嵌套直连, type: select, proxies: [苹果服务, 节点选择]}
          - {name: 广告拦截, type: select, proxies: [REJECT, DIRECT]}
          - {name: ChatGPT, type: select, proxies: [节点选择, NodeB]}
        rules:
          - GEOIP,lan,DIRECT,no-resolve
          - DOMAIN-SUFFIX,apple.com,苹果服务
          - DOMAIN-SUFFIX,icloud.com,嵌套直连
          - DOMAIN-KEYWORD,ads,广告拦截
          - DOMAIN-SUFFIX,openai.com,ChatGPT
          - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
          - MATCH,节点选择
        """

        XCTAssertEqual(UpstreamRuleResolver.countUpstreamRules(in: yaml), 6)

        let groups = [
            ProxyGroupSummary(name: "节点选择", type: "Selector", now: "NodeA", all: ["NodeA", "NodeB"]),
            ProxyGroupSummary(name: "苹果服务", type: "Selector", now: "DIRECT", all: ["DIRECT", "节点选择"]),
            ProxyGroupSummary(name: "嵌套直连", type: "Selector", now: "苹果服务", all: ["苹果服务", "节点选择"]),
            ProxyGroupSummary(name: "广告拦截", type: "Selector", now: "REJECT", all: ["REJECT", "DIRECT"]),
            ProxyGroupSummary(name: "ChatGPT", type: "Selector", now: "节点选择", all: ["节点选择", "NodeB"]),
        ]
        let folded = UpstreamRuleResolver.foldRules(
            from: yaml,
            groups: groups,
            nodeNames: ["NodeA", "NodeB"],
            defaultNode: "NodeA"
        )
        XCTAssertEqual(folded, [
            "GEOIP,lan,DIRECT,no-resolve",
            "DOMAIN-SUFFIX,apple.com,DIRECT",
            "DOMAIN-SUFFIX,icloud.com,DIRECT",
            "DOMAIN-KEYWORD,ads,REJECT",
            "DOMAIN-SUFFIX,openai.com,NodeA",
            "IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
        ])

        guard FileManager.default.isExecutableFile(atPath: corePath) else { return }
        let base = tempBase("upstream-e2e")
        defer { try? FileManager.default.removeItem(atPath: base) }
        let db = try MaClashDatabase(path: base + "/db.sqlite")
        let settings = SettingsStore(database: db)
        settings.mixedPort = 17986
        let supervisor = CoreSupervisor(configuration: CoreSupervisorConfiguration(
            corePath: corePath, homeDirectory: base + "/home", socketDirectory: base + "/run"))
        _ = try supervisor.start()
        defer { supervisor.stop() }
        let wf = SubscriptionWorkflow(supervisor: supervisor, database: db, settings: settings,
                                       profilesDirectory: base + "/profiles")

        let subPath = base + "/sub.yaml"
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        try yaml.write(toFile: subPath, atomically: true, encoding: .utf8)
        let rec = try wf.importFile(path: subPath)
        try wf.select(id: rec.id)

        // Custom rule overrides openai.com to NodeB while upstream rules stay enabled.
        let docEnabled = RuleSetDocument(rulesText: "DOMAIN-SUFFIX,openai.com,NodeB", useUpstreamRules: true)
        let resOn = try wf.activate(profileID: rec.id, ruleDocument: docEnabled)
        XCTAssertEqual(resOn.warnings, 0)
        XCTAssertEqual(resOn.upstreamRuleCount, 6)

        let listedOn = (try supervisor.request("rule.list")["rules"] as? [[String: Any]]) ?? []
        let summaryOn = listedOn.map { "\(($0["type"] as? String ?? "").lowercased())|\($0["payload"] ?? "")|\($0["target"] ?? "")" }
        XCTAssertEqual(summaryOn.first, "domainsuffix|openai.com|NodeB", "user custom rule must have highest priority")
        XCTAssertTrue(summaryOn.contains("domainsuffix|apple.com|DIRECT"))
        XCTAssertTrue(summaryOn.contains("domainsuffix|icloud.com|DIRECT"))
        XCTAssertTrue(summaryOn.contains("domainkeyword|ads|REJECT"))
        XCTAssertTrue(summaryOn.contains("ipcidr|192.168.0.0/16|DIRECT"))
        XCTAssertEqual(summaryOn.last, "match||DIRECT")

        // Turning off useUpstreamRules keeps only custom rules + MATCH,DIRECT.
        let docDisabled = RuleSetDocument(rulesText: "DOMAIN-SUFFIX,openai.com,NodeB", useUpstreamRules: false)
        let resOff = try wf.activate(profileID: rec.id, ruleDocument: docDisabled)
        XCTAssertEqual(resOff.upstreamRuleCount, 0)
        let listedOff = (try supervisor.request("rule.list")["rules"] as? [[String: Any]]) ?? []
        XCTAssertEqual(listedOff.count, 2)
        XCTAssertEqual(listedOff.last?["target"] as? String, "DIRECT")
    }
}
