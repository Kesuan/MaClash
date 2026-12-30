import Foundation
import CoreSupervisor

public enum TunnelHelperContract {
    public static let machServiceName = "com.maclash.app.helper"
    public static let plistName = "com.maclash.app.helper.plist"
    public static let label = "com.maclash.app.helper"
    public static let appBundleIdentifier = "com.maclash.app"
    public static let helperFileName = "MaClashHelper"
    public static let helperHashFileName = "MaClashHelper.sha256"
    public static let coreFileName = "FlClashCore"
    public static let coreHashFileName = "FlClashCore.sha256"
    public static let installDirectory = "/Library/Application Support/MaClash/helper"
    public static let installedHelperPath = installDirectory + "/" + helperFileName
    public static let installedHelperHashPath = installDirectory + "/" + helperHashFileName
    public static let installedCorePath = installDirectory + "/" + coreFileName
    public static let installedCoreHashPath = installDirectory + "/" + coreHashFileName
    public static let launchDaemonPlistPath = "/Library/LaunchDaemons/" + plistName
    /// Relative to the calling user's home directory; the helper derives it from the audit UID.
    public static let socketRelativePath = "Library/Application Support/MaClash/run/control.sock"
}

/// The only surface the privileged helper exposes over NSXPC. Data is a JSON-encoded
/// `TunnelCoreStartRequest`; no arbitrary path, environment or arguments are accepted.
@objc public protocol MaClashHelperXPCProtocol {
    func ping(_ reply: @escaping (String) -> Void)
    func startCore(_ requestData: Data, withReply reply: @escaping (Bool, String) -> Void)
    func stopCore(_ reply: @escaping (Bool) -> Void)
}

public struct TunnelCoreStartRequest: Codable, Equatable, Sendable {
    public let socketPath: String
    public let token: String

    public init(socketPath: String, token: String) {
        self.socketPath = socketPath
        self.token = token
    }

    public func encoded() -> Data { (try? JSONEncoder().encode(self)) ?? Data() }

    public static func decoded(_ data: Data) -> TunnelCoreStartRequest? {
        try? JSONDecoder().decode(TunnelCoreStartRequest.self, from: data)
    }
}

public enum TunnelHelperError: Error, LocalizedError, CustomStringConvertible {
    case notConnected
    case helperRejected(String)
    case xpc(String)
    case timeout
    case badReply

    public var description: String {
        switch self {
        case .notConnected: return "后台服务未连接"
        case .helperRejected(let message): return "后台服务拒绝请求：\(message)"
        case .xpc(let message): return "后台服务通信失败：\(message)"
        case .timeout: return "后台服务响应超时"
        case .badReply: return "后台服务返回了无效响应"
        }
    }
    public var errorDescription: String? { description }
}

private final class OnceResultBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var completed = false
    private var result: Result<T, Error>?

    func complete(_ value: Result<T, Error>) {
        lock.lock()
        guard !completed else { lock.unlock(); return }
        completed = true
        result = value
        lock.unlock()
        semaphore.signal()
    }

    func wait(timeout: TimeInterval) -> Result<T, Error> {
        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            return .failure(TunnelHelperError.timeout)
        }
        lock.lock()
        let out = result ?? .failure(TunnelHelperError.badReply)
        lock.unlock()
        return out
    }
}

/// App-side NSXPC client for MaClashHelper (privileged Mach service).
public final class TunnelHelperClient: @unchecked Sendable {
    private let lock = NSLock()
    private var connection: NSXPCConnection?

    public init() {}

    deinit { disconnect() }

    public func connect() {
        lock.lock()
        defer { lock.unlock() }
        if connection != nil { return }
        let c = NSXPCConnection(machServiceName: TunnelHelperContract.machServiceName, options: .privileged)
        c.remoteObjectInterface = NSXPCInterface(with: MaClashHelperXPCProtocol.self)
        c.invalidationHandler = { [weak self, weak c] in
            guard let self else { return }
            self.lock.lock()
            if self.connection === c { self.connection = nil }
            self.lock.unlock()
        }
        c.interruptionHandler = {}
        c.resume()
        connection = c
    }

    public func disconnect() {
        lock.lock()
        let current = connection
        connection = nil
        lock.unlock()
        current?.invalidate()
    }

    private func proxy(onError: @escaping (Error) -> Void) -> MaClashHelperXPCProtocol? {
        connect()
        lock.lock()
        let current = connection
        lock.unlock()
        return current?.remoteObjectProxyWithErrorHandler { error in
            onError(TunnelHelperError.xpc(error.localizedDescription))
        } as? MaClashHelperXPCProtocol
    }

    private func finish<T>(_ result: Result<T, Error>) -> Result<T, Error> {
        if case .failure(let error) = result, let helperError = error as? TunnelHelperError {
            switch helperError {
            case .timeout, .xpc, .notConnected:
                disconnect()
            case .helperRejected, .badReply:
                break
            }
        }
        return result
    }

    public func ping(timeout: TimeInterval = 3) -> Result<String, Error> {
        let box = OnceResultBox<String>()
        guard let proxy = proxy(onError: { box.complete(.failure($0)) }) else {
            return .failure(TunnelHelperError.notConnected)
        }
        proxy.ping { text in box.complete(.success(text)) }
        return finish(box.wait(timeout: timeout))
    }

    public func startCore(socketPath: String, token: String, timeout: TimeInterval = 5) -> Result<String, Error> {
        let box = OnceResultBox<String>()
        guard let proxy = proxy(onError: { box.complete(.failure($0)) }) else {
            return .failure(TunnelHelperError.notConnected)
        }
        let payload = TunnelCoreStartRequest(socketPath: socketPath, token: token).encoded()
        proxy.startCore(payload) { success, text in
            if success {
                box.complete(.success(text))
            } else {
                box.complete(.failure(TunnelHelperError.helperRejected(text)))
            }
        }
        return finish(box.wait(timeout: timeout))
    }

    public func stopCore(timeout: TimeInterval = 5) -> Result<Bool, Error> {
        let box = OnceResultBox<Bool>()
        guard let proxy = proxy(onError: { box.complete(.failure($0)) }) else {
            return .failure(TunnelHelperError.notConnected)
        }
        proxy.stopCore { success in box.complete(.success(success)) }
        return finish(box.wait(timeout: timeout))
    }
}

extension TunnelHelperClient: ExternalCoreController {
    public func startExternalCore(socketPath: String, token: String) throws {
        switch startCore(socketPath: socketPath, token: token, timeout: 10) {
        case .success: return
        case .failure(let error): throw error
        }
    }

    public func stopExternalCore() throws {
        switch stopCore(timeout: 5) {
        case .success(true): return
        case .success(false): throw TunnelHelperError.helperRejected("stopCore returned false")
        case .failure(let error): throw error
        }
    }
}
