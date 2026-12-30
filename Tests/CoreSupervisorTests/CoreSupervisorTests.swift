import XCTest
import Darwin
@testable import CoreSupervisor

final class CoreSupervisorTests: XCTestCase {
    private let corePath = "/Applications/FlClash.app/Contents/MacOS/FlClashCore"

    private final class ProcessExternalController: ExternalCoreController, @unchecked Sendable {
        private let corePath: String
        private var process: Process?

        init(corePath: String) {
            self.corePath = corePath
        }

        func startExternalCore(socketPath: String, token: String) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: corePath)
            process.arguments = [socketPath]
            let stdin = Pipe()
            process.standardInput = stdin
            try process.run()
            try stdin.fileHandleForWriting.write(contentsOf: Data((token + "\n").utf8))
            try stdin.fileHandleForWriting.close()
            self.process = process
        }

        func stopExternalCore() throws {
            guard let process else { return }
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            self.process = nil
        }
    }

    private func makeConfiguration() -> (CoreSupervisorConfiguration, String) {
        let base = "/tmp/maclash-m1-tests-\(UUID().uuidString.prefix(8))"
        return (
            CoreSupervisorConfiguration(
                corePath: corePath,
                homeDirectory: base + "/home",
                socketDirectory: base + "/run",
                startupTimeoutMs: 10_000,
                stopTimeoutMs: 2_000
            ),
            base
        )
    }

    private func requireCore() throws {
        if !FileManager.default.isExecutableFile(atPath: corePath) {
            throw XCTSkip("FlClashCore is not installed at \(corePath)")
        }
    }

    func testHelloAndM1ProbeFlow() throws {
        try requireCore()
        let (config, base) = makeConfiguration()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let supervisor = CoreSupervisor(configuration: config)
        let summary = try supervisor.start()
        XCTAssertEqual(summary.protocolVersion, 1)
        XCTAssertGreaterThanOrEqual(summary.methods.count, 70)
        XCTAssertTrue(summary.supports("core.init"))
        XCTAssertTrue(summary.supports("engine.start"))

        let configPath = base + "/profile.yaml"
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        try """
        mixed-port: 17911
        allow-lan: false
        mode: rule
        log-level: warning
        rules:
          - MATCH,DIRECT
        """.write(toFile: configPath, atomically: true, encoding: .utf8)

        let apply = try supervisor.request("config.apply", ["source": ["whole": ["path": configPath]]])
        XCTAssertEqual((apply["warnings"] as? [Any])?.count, 0)
        _ = try supervisor.request("engine.start")
        let state = try supervisor.request("engine.state", ["credit": 20])
        let snapshot = state["snapshot"] as? [String: Any]
        XCTAssertEqual(snapshot?["state"] as? String, "running")
        let traffic = try supervisor.request("traffic.watch", ["intervalMs": 100, "credit": 20])
        XCTAssertNotNil(traffic["sub"])
        _ = try supervisor.request("engine.stop")
        supervisor.stop()
        XCTAssertEqual(supervisor.phase, .idle)
    }

    func testTwentyStartStopCyclesLeaveNoSocket() throws {
        try requireCore()
        let (config, base) = makeConfiguration()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let supervisor = CoreSupervisor(configuration: config)
        for i in 0..<20 {
            let summary = try supervisor.start()
            XCTAssertEqual(summary.protocolVersion, 1, "cycle \(i)")
            supervisor.stop()
            XCTAssertEqual(supervisor.phase, .idle, "cycle \(i)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: config.socketDirectory + "/control.sock"), "cycle \(i) socket left")
        }
    }

    func testExternalControllerStartAndStop() throws {
        try requireCore()
        let (config, base) = makeConfiguration()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let controller = ProcessExternalController(corePath: corePath)
        let supervisor = CoreSupervisor(configuration: config)
        let summary = try supervisor.start(externalController: controller)
        XCTAssertEqual(summary.protocolVersion, 1)
        XCTAssertNil(supervisor.coreProcessIdentifier)
        supervisor.stop()
        XCTAssertEqual(supervisor.phase, .idle)
        XCTAssertFalse(FileManager.default.fileExists(atPath: config.socketDirectory + "/control.sock"))
    }

    func testKillCoreBecomesFailedThenRestartWorks() throws {
        try requireCore()
        let (config, base) = makeConfiguration()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let supervisor = CoreSupervisor(configuration: config)
        _ = try supervisor.start()
        let pid = supervisor.coreProcessIdentifier
        XCTAssertNotNil(pid)
        kill(pid!, SIGKILL)

        var sawFailed = false
        for _ in 0..<200 {
            if case .failed = supervisor.phase { sawFailed = true; break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertTrue(sawFailed, "phase should become .failed after SIGKILL")

        let summary = try supervisor.start()
        XCTAssertEqual(summary.protocolVersion, 1)
        if case .connected = supervisor.phase {} else { XCTFail("should be connected after restart") }
        supervisor.stop()
    }
}
