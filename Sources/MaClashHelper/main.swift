import Foundation
import Darwin
import Security
import CryptoKit
import OSLog
import AppCore

// MaClashHelper: a narrowly-scoped root LaunchDaemon driven over NSXPC.
// It validates the caller (code-signing requirement set on the listener + non-root EUID),
// validates the core by SHA-256, verifies the user's socket directory/inode ownership,
// then starts the core with the app-provided socket path and stdin token.

private let helperLogger = Logger(subsystem: TunnelHelperContract.machServiceName, category: "daemon")

func helperLog(_ message: String) {
    helperLogger.info("[uid=\(getuid(), privacy: .public) euid=\(geteuid(), privacy: .public)] \(message, privacy: .public)")
}

func currentExecutablePath() -> String {
    var buffer = [CChar](repeating: 0, count: 4096)
    var size = UInt32(buffer.count)
    if _NSGetExecutablePath(&buffer, &size) == 0 { return String(cString: buffer) }
    return CommandLine.arguments[0]
}

func sha256Hex(of url: URL) -> String? {
    guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

final class HelperEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var child: Process?
    private var allowedUID: uid_t?
    private let corePath: String
    private let expectedHash: String

    init() {
        let exeURL = URL(fileURLWithPath: currentExecutablePath()).resolvingSymlinksInPath()
        let exeDir = exeURL.deletingLastPathComponent()
        self.corePath = exeDir.appendingPathComponent(TunnelHelperContract.coreFileName).path
        let siblingHash = exeDir.appendingPathComponent(TunnelHelperContract.coreHashFileName)
        let bundleHash = exeDir.deletingLastPathComponent()
            .appendingPathComponent("Resources")
            .appendingPathComponent(TunnelHelperContract.coreHashFileName)
        let hashFile = FileManager.default.fileExists(atPath: siblingHash.path) ? siblingHash : bundleHash
        self.expectedHash = (try? String(contentsOf: hashFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        helperLog("init exe=\(exeURL.path) corePath=\(self.corePath) expectedHash=\(self.expectedHash.prefix(16))")
    }

    func start(_ request: TunnelCoreStartRequest, callerUID: uid_t) -> (Bool, String) {
        lock.lock(); defer { lock.unlock() }

        guard callerUID != 0 else { return (false, "caller must not be root") }
        if allowedUID == nil { allowedUID = callerUID }
        guard allowedUID == callerUID else { return (false, "caller uid not allowed") }
        guard let pw = getpwuid(callerUID) else { return (false, "no passwd entry") }
        let userHome = String(cString: pw.pointee.pw_dir)
        let expectedSocket = userHome + "/" + TunnelHelperContract.socketRelativePath
        guard request.socketPath == expectedSocket else { return (false, "socketPath not allowed") }

        // Verify the parent directory resolves without symlink escape and belongs to callerUID.
        let parentDir = (expectedSocket as NSString).deletingLastPathComponent
        var dirStat = stat()
        guard lstat(parentDir, &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR,
              dirStat.st_uid == callerUID else {
            return (false, "socket directory invalid or wrong owner")
        }

        var st = stat()
        guard lstat(expectedSocket, &st) == 0 else { return (false, "socket missing") }
        guard (st.st_mode & S_IFMT) == S_IFSOCK, st.st_uid == callerUID else { return (false, "socket type/owner") }

        guard request.token.utf8.count == 32,
              request.token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return (false, "bad token")
        }

        guard !expectedHash.isEmpty,
              let actual = sha256Hex(of: URL(fileURLWithPath: corePath)),
              actual == expectedHash else {
            return (false, "core hash mismatch")
        }
        guard child == nil else { return (false, "already running") }

        // Real UID -> user (files the core creates are chowned back), effective UID -> 0 (root).
        if getuid() != callerUID || geteuid() != 0 {
            let rc = setreuid(callerUID, 0)
            if rc != 0 { return (false, "setreuid failed: \(errno)") }
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: corePath)
        process.arguments = [expectedSocket]
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": userHome]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let input = Pipe()
        process.standardInput = input
        do { try process.run() } catch { return (false, "process.run: \(error)") }
        if let tokenData = (request.token + "\n").data(using: .utf8) {
            try? input.fileHandleForWriting.write(contentsOf: tokenData)
        }
        try? input.fileHandleForWriting.close()
        child = process

        process.terminationHandler = { [weak self] p in
            self?.lock.lock()
            if self?.child === p { self?.child = nil }
            self?.lock.unlock()
            helperLog("core exited status=\(p.terminationStatus)")
        }

        helperLog("started core pid=\(process.processIdentifier) callerUID=\(callerUID)")
        return (true, "pid=\(process.processIdentifier)")
    }

    func stop() -> Bool {
        lock.lock()
        guard let process = child else {
            lock.unlock()
            return true
        }
        lock.unlock()

        process.terminate()
        let deadline = Date().addingTimeInterval(2.0)
        while process.isRunning && Date() < deadline { usleep(20_000) }
        if process.isRunning {
            _ = kill(process.processIdentifier, SIGKILL)
            let killDeadline = Date().addingTimeInterval(1.0)
            while process.isRunning && Date() < killDeadline { usleep(20_000) }
        }
        process.waitUntilExit()

        lock.lock()
        if child === process { child = nil }
        lock.unlock()
        helperLog("stopped core pid=\(process.processIdentifier)")
        return !process.isRunning
    }
}

final class HelperService: NSObject, MaClashHelperXPCProtocol {
    let engine: HelperEngine
    let callerUID: uid_t

    init(engine: HelperEngine, callerUID: uid_t) {
        self.engine = engine
        self.callerUID = callerUID
    }

    @objc func ping(_ reply: @escaping (String) -> Void) {
        reply("MaClashHelper uid=\(getuid()) euid=\(geteuid()) callersUID=\(callerUID)")
    }

    @objc func startCore(_ requestData: Data, withReply reply: @escaping (Bool, String) -> Void) {
        guard let request = TunnelCoreStartRequest.decoded(requestData) else {
            reply(false, "bad request"); return
        }
        let (ok, message) = engine.start(request, callerUID: callerUID)
        helperLog("startCore -> ok=\(ok) message=\(message)")
        reply(ok, message)
    }

    @objc func stopCore(_ reply: @escaping (Bool) -> Void) {
        reply(engine.stop())
    }
}

final class HelperListenerDelegate: NSObject, NSXPCListenerDelegate {
    let engine = HelperEngine()

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        let uid = newConnection.effectiveUserIdentifier
        guard uid != 0 else { helperLog("reject caller uid 0"); return false }
        newConnection.exportedInterface = NSXPCInterface(with: MaClashHelperXPCProtocol.self)
        newConnection.exportedObject = HelperService(engine: engine, callerUID: uid)
        newConnection.invalidationHandler = { helperLog("connection invalidated uid=\(uid)") }
        newConnection.interruptionHandler = { helperLog("connection interrupted uid=\(uid)") }
        newConnection.resume()
        helperLog("accepted connection pid=\(newConnection.processIdentifier) uid=\(uid)")
        return true
    }
}

let helperDelegate = HelperListenerDelegate()
let helperListener = NSXPCListener(machServiceName: TunnelHelperContract.machServiceName)
helperListener.delegate = helperDelegate
helperListener.setConnectionCodeSigningRequirement("identifier \"\(TunnelHelperContract.appBundleIdentifier)\"")
helperListener.resume()
helperLog("listener started mach=\(TunnelHelperContract.machServiceName)")
RunLoop.main.run()
