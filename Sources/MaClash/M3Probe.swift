import Foundation
import AppCore
import ConcordKit
import CoreSupervisor

enum M3Probe {
    static func runExternalSupervisorProbe() -> Int32 {
        let controller = TunnelServiceController()
        print("[M6] helper status=\(controller.statusText)")
        guard controller.status == .enabled else {
            print("[M6] RESULT: SKIP helper is not approved")
            return 2
        }
        let base = "/tmp/maclash-m6-tun-\(UUID().uuidString.prefix(8))"
        defer { try? FileManager.default.removeItem(atPath: base) }
        do {
            try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
            let supervisor = CoreSupervisor(configuration: CoreSupervisorConfiguration(
                corePath: MaClashPaths.defaultCorePath,
                homeDirectory: base + "/home",
                socketDirectory: MaClashPaths.socketDirectory,
                startupTimeoutMs: 10_000,
                stopTimeoutMs: 3_000
            ))
            _ = try supervisor.start(externalController: TunnelHelperClient())
            let configPath = base + "/direct.yaml"
            try """
            mixed-port: 17970
            allow-lan: false
            mode: rule
            log-level: warning
            rules:
              - MATCH,DIRECT
            """.write(toFile: configPath, atomically: true, encoding: .utf8)
            _ = try supervisor.request("config.apply", ["source": ["whole": ["path": configPath]]])
            _ = try supervisor.request("engine.start")
            _ = try supervisor.request("tun.start", ["source": ["kind": "device"]])
            let state = try supervisor.request("engine.state")
            let snapshot = state["snapshot"] as? [String: Any] ?? [:]
            guard snapshot["state"] as? String == "running", (snapshot["faults"] as? [Any])?.isEmpty == true else {
                print("[M6] RESULT: FAIL engine state after tun.start")
                supervisor.stop()
                return 1
            }
            _ = try supervisor.request("tun.stop")
            _ = try supervisor.request("engine.stop")
            supervisor.stop()
            print("[M6] RESULT: PASS external supervisor + tun.start/stop")
            return 0
        } catch {
            print("[M6] RESULT: FAIL \(error)")
            return 1
        }
    }

    static func run() -> Int32 {
        let controller = TunnelServiceController()
        print("[M3] before status=\(controller.statusText)")
        if ProcessInfo.processInfo.environment["M3_UNREGISTER_ONLY"] == "1" {
            do { try controller.unregister(); print("[M3] unregister only done") } catch { print("[M3] unregister only err: \(error)") }
            print("[M3] after=\(controller.statusText)")
            return 0
        }
        if ProcessInfo.processInfo.environment["M3_RELOAD_HELPER"] == "1" {
            do { try controller.unregister(); print("[M3] unregistered for reload") } catch { print("[M3] unregister reload threw: \(error)") }
            sleep(1)
        }
        for attempt in 0..<3 {
            do { try controller.register(); print("[M3] register() attempt \(attempt) ok") }
            catch { print("[M3] register() attempt \(attempt) threw: \(error)") }
            print("[M3] status after register=\(controller.statusText)")
            if controller.status == .enabled { break }
            if controller.status == .requiresApproval {
                TunnelServiceController.openSystemSettingsLoginItems()
                print("[M3] opened System Settings Login Items; waiting for approval...")
                sleep(3)
            }
        }
        guard controller.status == .enabled else { print("[M3] RESULT: FAIL status=\(controller.statusText)"); return 1 }

        let client = TunnelHelperClient()
        client.connect()
        switch client.ping(timeout: 5) {
        case .success(let text): print("[M3] XPC ping -> \(text)")
        case .failure(let error): print("[M3] XPC ping FAILED: \(error)"); return 1
        }

        do {
            try PrivateDirectory.create(MaClashPaths.socketDirectory)
            try PrivateDirectory.create(MaClashPaths.homeDirectory)
            let socketPath = MaClashPaths.socketDirectory + "/control.sock"
            let listener = UnixSocketListener(path: socketPath)
            try listener.start()
            let token = SessionToken.generate()
            let start = client.startCore(socketPath: socketPath, token: token, timeout: 10)
            guard case .success(let message) = start else {
                print("[M3] startCore FAILED: \(start)")
                listener.close()
                return 1
            }
            print("[M3] helper startCore -> \(message)")

            let connection = try listener.accept(timeoutMs: 10_000)
            try ConcordHandshake.respond(on: connection, token: token)
            let rpc = ConcordRPCClient(connection: connection)
            try rpc.start()
            let hello = try rpc.hello(clientName: "MaClashM3", clientVersion: "0.1.0")
            print("[M3] core.hello protocol=\(hello.protocolVersion) methods=\(hello.methods.count)")
            _ = try rpc.coreInit(home: MaClashPaths.homeDirectory)

            let configPath = MaClashPaths.homeDirectory + "/m3-probe.yaml"
            if ProcessInfo.processInfo.environment["M3_E2E_URL"] != nil {
                try """
                mixed-port: 17940
                allow-lan: false
                mode: rule
                log-level: warning
                proxies:
                  - name: NodeA
                    type: socks5
                    server: 127.0.0.1
                    port: 1080
                rules:
                  - MATCH,NodeA
                """.write(toFile: configPath, atomically: true, encoding: .utf8)
            } else {
                try """
                mixed-port: 17940
                allow-lan: false
                mode: rule
                log-level: warning
                rules:
                  - MATCH,DIRECT
                """.write(toFile: configPath, atomically: true, encoding: .utf8)
            }
            let apply = try rpc.configApply(wholePath: configPath)
            print("[M3] config.apply warnings=\((apply["warnings"] as? [Any])?.count ?? -1)")
            _ = try rpc.engineStart()
            let tun = try rpc.request("tun.start", ["source": ["kind": "device"]])
            print("[M3] tun.start reply=\(JSONText.string(tun))")
            let state = try rpc.engineState()
            print("[M3] engine.state=\(state.state) faults=\(state.faults)")
            guard state.state == "running", state.faults.isEmpty else { print("[M3] RESULT: FAIL tun fault"); return 1 }
            if let e2e = ProcessInfo.processInfo.environment["M3_E2E_URL"] {
                let curl = Process(); curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
                curl.arguments = ["-sS", "--max-time", "10", e2e]
                let out = Pipe(); curl.standardOutput = out; curl.standardError = out
                try curl.run(); curl.waitUntilExit()
                let body = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                print("[M3] curl via TUN (NodeA socks5) exit=\(curl.terminationStatus) body=\(body.trimmingCharacters(in: .whitespacesAndNewlines))")
                guard curl.terminationStatus == 0 else { print("[M3] RESULT: FAIL e2e curl"); return 1 }
            }

            // Hold long enough for an external ifconfig/route check if M3_HOLD=1.
            if ProcessInfo.processInfo.environment["M3_HOLD"] == "1" {
                print("[M3] holding TUN..."); fflush(stdout); sleep(4)
            }
            _ = try rpc.request("tun.stop")
            _ = try rpc.engineStop()
            connection.close(); listener.close()
            _ = client.stopCore()
            print("[M3] tun.stop + engine.stop + stopCore ok")
            print("[M3] RESULT: PASS")
            return 0
        } catch {
            print("[M3] RESULT: FAIL \(error)")
            return 1
        }
    }
}
