import Foundation
import CoreSupervisor
import ConcordKit
import AppCore

enum M2Probe {
    static func run() -> Int32 {
        let base = "/tmp/maclash-m2-probe-\(getpid())"
        do {
            try? FileManager.default.removeItem(atPath: base)
            try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
            let db = try MaClashDatabase(path: base + "/db.sqlite")
            let settings = SettingsStore(database: db)
            settings.mixedPort = 17930
            let corePath = ProcessInfo.processInfo.environment["MACLASH_CORE_PATH"]
                ?? "/Applications/FlClash.app/Contents/MacOS/FlClashCore"
            let supervisor = CoreSupervisor(configuration: CoreSupervisorConfiguration(
                corePath: corePath, homeDirectory: base + "/home", socketDirectory: base + "/run"))
            _ = try supervisor.start()
            let wf = SubscriptionWorkflow(supervisor: supervisor, database: db, settings: settings,
                                           profilesDirectory: base + "/profiles")

            let sub = """
            mixed-port: 17931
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
            let subPath = base + "/sub.yaml"
            try sub.write(toFile: subPath, atomically: true, encoding: .utf8)
            let rec = try wf.importFile(path: subPath, name: "M2 测试订阅")
            try wf.select(id: rec.id)
            let activation = try wf.activate(profileID: rec.id)
            print("[M2] activation nodeCount=\(activation.nodeCount) defaultNode=\(activation.defaultNode) warnings=\(activation.warnings) digest=\(activation.digest ?? "null")")

            if let checkURL = ProcessInfo.processInfo.environment["MACLASH_M2_CHECK_URL"] {
                let curl = Process()
                curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
                curl.arguments = ["-sS", "--max-time", "10", "--proxy", "http://127.0.0.1:17930", checkURL]
                let out = Pipe(); curl.standardOutput = out; curl.standardError = out
                try curl.run(); curl.waitUntilExit()
                let body = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                print("[M2] curl via mixed-port exit=\(curl.terminationStatus) body=\(body.trimmingCharacters(in: .whitespacesAndNewlines))")
                guard curl.terminationStatus == 0 else { print("[M2] RESULT: FAIL curl"); return 1 }
            }

            let groups = try wf.fetchProxyGroups()
            let names = groups.selectableNodes.map(\.name).sorted()
            print("[M2] selectableNodes=\(names) nonGlobalGroups=\(groups.groupNames.filter { $0 != "GLOBAL" })")
            guard !names.contains("REJECT-DROP"), names == ["NodeA", "NodeB"] else { print("[M2] RESULT: FAIL nodes"); return 1 }
            guard groups.groupNames.filter({ $0 != "GLOBAL" }).isEmpty else { print("[M2] RESULT: FAIL groups"); return 1 }

            let before = try wf.general()
            print("[M2] general mode=\(before.mode.rawValue) mixedPort=\(before.mixedPort)")
            guard before.mixedPort == 17930, before.mode == .rule else { print("[M2] RESULT: FAIL general"); return 1 }
            _ = try wf.setMode(.global); guard try wf.general().mode == .global else { return 1 }
            _ = try wf.setMode(.direct); guard try wf.general().mode == .direct else { return 1 }
            _ = try wf.setMode(.rule); guard try wf.general().mode == .rule else { return 1 }
            let changed = try wf.setGlobalNode("NodeB")
            print("[M2] setGlobalNode changed=\(changed)")
            try wf.setDefaultNode("NodeB")
            let after = try wf.allProfiles().first
            print("[M2] after setDefaultNode: \(after?.defaultNode ?? "nil")")
            guard after?.defaultNode == "NodeB" else { return 1 }
            if let checkURL = ProcessInfo.processInfo.environment["MACLASH_M2_CHECK_URL"] {
                let curl = Process(); curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
                curl.arguments = ["-sS", "--max-time", "10", "--proxy", "http://127.0.0.1:17930", checkURL]
                let out = Pipe(); curl.standardOutput = out; curl.standardError = out
                try curl.run(); curl.waitUntilExit()
                let body = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                print("[M2] curl after switch defaultNode→NodeB exit=\(curl.terminationStatus) body=\(body.trimmingCharacters(in: .whitespacesAndNewlines))")
                guard curl.terminationStatus == 0 else { return 1 }
            }

            let delay = try wf.testDelay(node: "NodeA", timeoutMs: 300)
            print("[M2] delay.test NodeA value=\(delay.value) (with local socks server: positive ms)")
            supervisor.stop()
            print("[M2] RESULT: PASS")
            try? FileManager.default.removeItem(atPath: base)
            return 0
        } catch {
            print("[M2] RESULT: FAIL \(error)")
            return 1
        }
    }
}
