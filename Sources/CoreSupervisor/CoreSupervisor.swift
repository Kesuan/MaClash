import Foundation
import Darwin
import ConcordKit

public struct CoreSupervisorConfiguration: Sendable {
    public var corePath: String
    public var homeDirectory: String
    public var socketDirectory: String
    public var clientName: String = "MaClash"
    public var clientVersion: String = "0.1.1"
    public var startupTimeoutMs: Int = 10_000
    public var stopTimeoutMs: Int = 3_000

    public init(corePath: String, homeDirectory: String, socketDirectory: String,
                clientName: String = "MaClash", clientVersion: String = "0.1.1",
                startupTimeoutMs: Int = 10_000, stopTimeoutMs: Int = 3_000) {
        self.corePath = corePath
        self.homeDirectory = homeDirectory
        self.socketDirectory = socketDirectory
        self.clientName = clientName
        self.clientVersion = clientVersion
        self.startupTimeoutMs = startupTimeoutMs
        self.stopTimeoutMs = stopTimeoutMs
    }
}

public enum CorePhase: Equatable, Sendable {
    case idle
    case starting
    case connected(CoreHelloSummary)
    case stopping
    case failed(String)
}

public enum CoreSupervisorError: Error, LocalizedError, CustomStringConvertible {
    case invalidConfiguration(String)
    case notStarted
    case alreadyConnected
    case startupFailed(String)

    public var description: String {
        switch self {
        case .invalidConfiguration(let m): return "invalid configuration: \(m)"
        case .notStarted: return "core is not connected"
        case .alreadyConnected: return "core is already connected"
        case .startupFailed(let m): return "core startup failed: \(m)"
        }
    }

    public var errorDescription: String? { description }
}

public protocol ExternalCoreController: AnyObject {
    func startExternalCore(socketPath: String, token: String) throws
    func stopExternalCore() throws
}

/// Owns one Concord core process and its host-side session.
///
/// `start()` performs: private directory -> Unix listener -> spawn core with token on stdin ->
/// accept -> HMAC handshake -> core.hello -> core.init -> connected.
/// `stop()` sends engine.stop (best effort), closes the socket (the core exits), waits with SIGKILL fallback, then cleans up.
/// A monitored process exit after `connected` transitions to `.failed` so the UI can show it and retry.
public final class CoreSupervisor: @unchecked Sendable {
    public let configuration: CoreSupervisorConfiguration

    private let lock = NSLock()
    private let operationLock = NSRecursiveLock()
    private var _phase: CorePhase = .idle
    private var generation = 0
    private var listener: UnixSocketListener?
    private var connection: WireConnection?
    private var rpc: ConcordRPCClient?
    private var process: Process?
    private var externalController: ExternalCoreController?

    /// Called after every phase change, on the thread that caused it.
    public var onPhaseChange: ((CorePhase) -> Void)?

    public init(configuration: CoreSupervisorConfiguration) {
        self.configuration = configuration
    }

    public var phase: CorePhase {
        lock.lock(); defer { lock.unlock() }
        return _phase
    }

    @discardableResult
    public func start(externalController: ExternalCoreController? = nil) throws -> CoreHelloSummary {
        operationLock.lock()
        defer { operationLock.unlock() }

        switch phase {
        case .connected(let summary): return summary
        case .starting: throw CoreSupervisorError.alreadyConnected
        case .failed: cleanupResources()
        default: break
        }

        let myGeneration: Int
        lock.lock()
        generation += 1
        myGeneration = generation
        self.externalController = externalController
        _phase = .starting
        lock.unlock()
        notifyPhaseChange(.starting)

        do {
            let summary = try performStart(generation: myGeneration, externalController: externalController)
            lock.lock()
            _phase = .connected(summary)
            lock.unlock()
            notifyPhaseChange(.connected(summary))
            return summary
        } catch {
            cleanupResources()
            let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            lock.lock()
            _phase = .failed(message)
            lock.unlock()
            notifyPhaseChange(.failed(message))
            throw CoreSupervisorError.startupFailed(message)
        }
    }

    public func stop() {
        operationLock.lock()
        defer { operationLock.unlock() }

        let current = phase
        switch current {
        case .idle: return
        case .starting, .stopping: break
        case .failed:
            cleanupResources()
            setPhase(.idle)
            return
        case .connected: break
        }

        setPhase(.stopping)

        lock.lock()
        let activeRPC = rpc
        let activeExternal = externalController
        let activeConnection = connection
        let activeProcess = process
        externalController = nil
        lock.unlock()

        if let activeRPC {
            _ = try? activeRPC.engineStop()
        }
        if let activeExternal {
            try? activeExternal.stopExternalCore()
        }
        activeConnection?.close()

        if let activeProcess {
            terminateProcess(activeProcess, gracePeriodMs: configuration.stopTimeoutMs)
        }

        cleanupResources()
        setPhase(.idle)
    }

    @discardableResult
    public func restart(externalController: ExternalCoreController? = nil) throws -> CoreHelloSummary {
        operationLock.lock()
        defer { operationLock.unlock() }
        stop()
        return try start(externalController: externalController)
    }

    /// Send a request on the connected session.
    public func request(_ method: String, _ params: [String: Any] = [:], timeoutMs: Int = 30_000) throws -> [String: Any] {
        lock.lock()
        let currentRPC = rpc
        let connected: Bool
        if case .connected = _phase { connected = true } else { connected = false }
        lock.unlock()

        guard connected, let currentRPC else { throw CoreSupervisorError.notStarted }
        return try currentRPC.request(method, params, timeoutMs: timeoutMs)
    }

    /// The peer process id while a session is alive.
    public var coreProcessIdentifier: Int32? {
        lock.lock(); defer { lock.unlock() }
        return process?.isRunning == true ? process?.processIdentifier : nil
    }

    // MARK: - start internals

    private func performStart(generation: Int, externalController: ExternalCoreController?) throws -> CoreHelloSummary {
        if externalController == nil {
            guard FileManager.default.isExecutableFile(atPath: configuration.corePath) else {
                throw CoreSupervisorError.invalidConfiguration("core not executable: \(configuration.corePath)")
            }
        }
        try PrivateDirectory.create(configuration.homeDirectory)
        try PrivateDirectory.create(configuration.socketDirectory)

        let socketPath = (configuration.socketDirectory as NSString).appendingPathComponent("control.sock")
        let listener = UnixSocketListener(path: socketPath)
        try listener.start()
        lock.lock()
        self.listener = listener
        lock.unlock()

        let token = SessionToken.generate()
        precondition(token.count == SessionToken.length)

        var spawnedProcess: Process?
        if let externalController {
            try externalController.startExternalCore(socketPath: socketPath, token: token)
        } else {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: configuration.corePath)
            process.arguments = [socketPath]
            process.currentDirectoryURL = URL(fileURLWithPath: configuration.homeDirectory)
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            let stdin = Pipe()
            process.standardInput = stdin

            try process.run()
            if let data = (token + "\n").data(using: .utf8) {
                try stdin.fileHandleForWriting.write(contentsOf: data)
            }
            try stdin.fileHandleForWriting.close()
            spawnedProcess = process
            lock.lock()
            self.process = process
            lock.unlock()
        }

        let connection = try listener.accept(timeoutMs: configuration.startupTimeoutMs)
        // Close listening socket once the single core connection is accepted.
        listener.close()
        lock.lock()
        self.listener = nil
        self.connection = connection
        lock.unlock()

        try ConcordHandshake.respond(on: connection, token: token)

        let rpc = ConcordRPCClient(connection: connection)
        try rpc.start()
        lock.lock()
        self.rpc = rpc
        lock.unlock()

        rpc.onClose = { [weak self] error in
            self?.sessionDidClose(generation: generation, message: "core connection closed: \(error)")
        }

        let summary = try rpc.hello(clientName: configuration.clientName, clientVersion: configuration.clientVersion)
        guard summary.supports("core.init"), summary.supports("engine.start") else {
            throw WireError.protocolError("core.hello is missing core.init/engine.start")
        }
        _ = try rpc.coreInit(home: configuration.homeDirectory)

        if let spawnedProcess {
            spawnedProcess.terminationHandler = { [weak self] proc in
                self?.sessionDidClose(generation: generation, message: "core exited unexpectedly (status \(proc.terminationStatus))")
            }
        }
        return summary
    }

    private func sessionDidClose(generation: Int, message: String) {
        lock.lock()
        let expected = (self.generation == generation)
        var shouldNotify = false
        var activeConnection: WireConnection?
        if expected, case .connected = _phase {
            _phase = .failed(message)
            shouldNotify = true
            activeConnection = connection
        }
        let currentPhase = _phase
        lock.unlock()

        if shouldNotify {
            activeConnection?.close()
            notifyPhaseChange(currentPhase)
        }
    }

    private func terminateProcess(_ process: Process, gracePeriodMs: Int) {
        guard process.isRunning else { return }
        let deadline = Date().addingTimeInterval(Double(max(100, gracePeriodMs)) / 1000.0)
        while process.isRunning && Date() < deadline { usleep(20_000) }
        if process.isRunning {
            process.terminate()
            let termDeadline = Date().addingTimeInterval(0.5)
            while process.isRunning && Date() < termDeadline { usleep(20_000) }
        }
        if process.isRunning {
            _ = kill(process.processIdentifier, SIGKILL)
        }
        process.waitUntilExit()
    }

    private func cleanupResources() {
        lock.lock()
        let activeConnection = connection
        let activeListener = listener
        let activeExternal = externalController
        let activeProcess = process
        connection = nil
        rpc = nil
        listener = nil
        externalController = nil
        process = nil
        lock.unlock()

        activeConnection?.close()
        activeListener?.close()
        let socketPath = (configuration.socketDirectory as NSString).appendingPathComponent("control.sock")
        try? FileManager.default.removeItem(atPath: socketPath)

        if let activeExternal {
            try? activeExternal.stopExternalCore()
        }
        if let activeProcess {
            terminateProcess(activeProcess, gracePeriodMs: 500)
        }
    }

    private func setPhase(_ phase: CorePhase) {
        lock.lock(); _phase = phase; lock.unlock()
        notifyPhaseChange(phase)
    }

    private func notifyPhaseChange(_ phase: CorePhase) {
        onPhaseChange?(phase)
    }
}
