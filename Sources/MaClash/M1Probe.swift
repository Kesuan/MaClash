import Foundation
import CoreSupervisor
import ConcordKit

enum M1Probe {
    static func run() -> Int32 {
        let base = "/tmp/maclash-m1-probe-\(getpid())"
        let home = base + "/home"
        let socketDir = base + "/run"
        let config = base + "/profile.yaml"
        let fm = FileManager.default

        do {
            try? fm.removeItem(atPath: base)
            try fm.createDirectory(atPath: base, withIntermediateDirectories: true)
            try """
            mixed-port: 17910
            allow-lan: false
            mode: rule
            log-level: warning
            rules:
              - MATCH,DIRECT
            """.write(toFile: config, atomically: true, encoding: .utf8)

            let corePath = ProcessInfo.processInfo.environment["MACLASH_CORE_PATH"]
                ?? "/Applications/FlClash.app/Contents/MacOS/FlClashCore"
            let supervisor = CoreSupervisor(configuration: CoreSupervisorConfiguration(
                corePath: corePath, homeDirectory: home, socketDirectory: socketDir))
            let summary = try supervisor.start()
            print("[M1] core.hello protocol=\(summary.protocolVersion) methods=\(summary.methods.count) server=\(summary.serverImplementation) \(summary.serverVersion)")
            guard summary.protocolVersion == 1, summary.methods.count >= 70 else {
                print("[M1] RESULT: FAIL unexpected hello")
                return 1
            }

            let apply = try supervisor.request("config.apply", ["source": ["whole": ["path": config]]])
            let warnings = (apply["warnings"] as? [Any])?.count ?? -1
            print("[M1] config.apply warnings=\(warnings) digest=\(apply["digest"] ?? "null")")
            guard warnings == 0 else { return 1 }

            _ = try supervisor.request("engine.start")
            let stateResult = try supervisor.request("engine.state", ["credit": 20])
            print("[M1] engine.state=\(JSONText.string(stateResult["snapshot"] ?? stateResult))")

            let traffic = try supervisor.request("traffic.watch", ["intervalMs": 200, "credit": 50])
            print("[M1] traffic.watch sub=\(traffic["sub"] ?? "?") snapshot=\(JSONText.string(traffic["snapshot"] ?? ""))")

            let stats = try supervisor.request("core.stats")
            print("[M1] core.stats=\(JSONText.string(stats))")

            _ = try supervisor.request("engine.stop")
            supervisor.stop()
            print("[M1] RESULT: PASS")
            try? fm.removeItem(atPath: base)
            return 0
        } catch {
            print("[M1] RESULT: FAIL \(error)")
            return 1
        }
    }
}
