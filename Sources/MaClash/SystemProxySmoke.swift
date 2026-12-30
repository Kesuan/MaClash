import Foundation
import AppCore

enum SystemProxySmoke {
    static func run() -> Int32 {
        let snapshotPath = "/tmp/maclash-m2-system-proxy-live-\(getpid()).json"
        let manager = SystemProxyManager(snapshotPath: snapshotPath)
        var restored = false
        do {
            let before = try manager.snapshot()
            print("[SP] services=\(before.services.map(\.service))")
            print("[SP] before web enabled=\(before.services.map { "\($0.service)=\($0.web.enabled)" })")
            defer {
                if !restored { try? manager.restore(before) }
            }
            try manager.enable(port: 17930)
            let after = try manager.snapshot()
            let enabled = after.services.filter { $0.web.enabled && $0.web.server == "127.0.0.1" && $0.web.port == 17930 }
            print("[SP] after enable: \(enabled.count)/\(after.services.count) services point to 127.0.0.1:17930")
            guard !enabled.isEmpty else { print("[SP] RESULT: FAIL enable"); return 1 }

            try manager.restore(before)
            restored = true
            let final = try manager.snapshot()
            print("[SP] after restore: servicesEqual=\(final.services == before.services)")
            guard final.services == before.services else { print("[SP] RESULT: FAIL restore"); return 1 }
            print("[SP] RESULT: PASS")
            try? FileManager.default.removeItem(atPath: snapshotPath)
            return 0
        } catch {
            print("[SP] RESULT: FAIL \(error)")
            if !restored { try? manager.restore(snapshotPath: snapshotPath) }
            return 1
        }
    }
}

private extension SystemProxyManager {
    /// Best-effort restore from a snapshot file path (used only in failure cleanup).
    func restore(snapshotPath: String) throws {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: snapshotPath)),
              let snapshot = try? JSONDecoder().decode(SystemProxySnapshot.self, from: data) else { return }
        try restore(snapshot)
    }
}
