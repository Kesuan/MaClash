import Foundation

public struct RPCError: Error, LocalizedError, CustomStringConvertible {
    public let code: Int?
    public let message: String
    public let dataDescription: String?

    init(object: [String: Any]) {
        self.code = (object["code"] as? NSNumber)?.intValue
        self.message = object["message"] as? String ?? "unknown JSON-RPC error"
        self.dataDescription = object["data"].map { JSONText.string($0) }
    }

    public var description: String {
        var text = "JSON-RPC error"
        if let code { text += " \(code)" }
        text += ": \(message)"
        if let dataDescription { text += " data=\(dataDescription)" }
        return text
    }

    public var errorDescription: String? { description }
}

public enum JSONText {
    public static func string(_ value: Any) -> String {
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return String(describing: value)
    }
}

private final class PendingRequest {
    let semaphore = DispatchSemaphore(value: 0)
    /// Protected by ConcordRPCClient.stateLock.
    var result: Result<[String: Any], Error>?
}

/// JSON-RPC 2.0 over a Concord wire connection: request ids, asynchronous responses,
/// server notifications, $/cancel and $/credit.
public final class ConcordRPCClient: @unchecked Sendable {
    public let connection: WireConnection
    public let maxBufferedNotifications: Int

    private let stateLock = NSLock()
    private var nextID = 0
    private var pending: [Int: PendingRequest] = [:]
    private var notifications: [[String: Any]] = []
    private var started = false
    private var closedError: Error?

    public var onNotification: (([String: Any]) -> Void)?
    public var onClose: ((Error) -> Void)?

    public init(connection: WireConnection, maxBufferedNotifications: Int = 256) {
        self.connection = connection
        self.maxBufferedNotifications = max(0, maxBufferedNotifications)
    }

    deinit { connection.close() }

    public func start() throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !started else { return }
        started = true
        let thread = Thread { [weak self] in self?.readLoop() }
        thread.name = "ConcordKit.RPCReader"
        thread.start()
    }

    public func request(_ method: String, _ params: [String: Any] = [:], timeoutMs: Int = 30_000) throws -> [String: Any] {
        let id: Int
        let pendingRequest = PendingRequest()
        stateLock.lock()
        if let closedError {
            stateLock.unlock()
            throw closedError
        }
        nextID += 1
        id = nextID
        pending[id] = pendingRequest
        stateLock.unlock()

        let message: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params,
        ]
        do {
            let data = try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
            try connection.writeFrame(data)
        } catch {
            stateLock.lock()
            pending.removeValue(forKey: id)
            stateLock.unlock()
            throw error
        }

        let outcome = pendingRequest.semaphore.wait(timeout: .now() + .milliseconds(timeoutMs))
        stateLock.lock()
        pending.removeValue(forKey: id)
        let result = pendingRequest.result
        stateLock.unlock()

        if outcome == .timedOut {
            _ = try? cancel(id: id)
            throw WireError.timeout("\(method) after \(timeoutMs) ms")
        }
        guard let result else { throw WireError.connectionClosed }
        return try result.get()
    }

    /// Send a JSON-RPC notification (no id): $/credit and $/cancel use this path.
    public func notify(_ method: String, _ params: [String: Any]) throws {
        let message: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
        let data = try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
        try connection.writeFrame(data)
    }

    public func credit(sub: Int, n: Int) throws { try notify("$/credit", ["sub": sub, "n": n]) }
    public func cancel(id: Int) throws { try notify("$/cancel", ["id": id]) }

    /// A snapshot of server notifications received so far (non-destructive).
    public func notificationsSnapshot() -> [[String: Any]] {
        stateLock.lock(); defer { stateLock.unlock() }
        return notifications
    }

    /// Remove and return all buffered notifications so far.
    public func takeNotifications() -> [[String: Any]] {
        stateLock.lock(); defer { stateLock.unlock() }
        let copy = notifications
        notifications.removeAll()
        return copy
    }

    private func readLoop() {
        do {
            while true {
                let frame = try connection.readFrame()
                guard let object = try JSONSerialization.jsonObject(with: frame) as? [String: Any] else {
                    throw WireError.malformedFrame("not a JSON object")
                }
                if object["id"] != nil, object["method"] == nil,
                   let id = (object["id"] as? NSNumber)?.intValue {
                    let responseResult: Result<[String: Any], Error>
                    if let error = object["error"] as? [String: Any] {
                        responseResult = .failure(RPCError(object: error))
                    } else if let result = object["result"] as? [String: Any] {
                        responseResult = .success(result)
                    } else {
                        responseResult = .success([:])
                    }

                    stateLock.lock()
                    let target = pending.removeValue(forKey: id)
                    target?.result = responseResult
                    stateLock.unlock()

                    if let target {
                        target.semaphore.signal()
                        continue
                    }
                }

                if maxBufferedNotifications > 0 {
                    stateLock.lock()
                    if notifications.count >= maxBufferedNotifications {
                        notifications.removeFirst(notifications.count - maxBufferedNotifications + 1)
                    }
                    notifications.append(object)
                    stateLock.unlock()
                }
                onNotification?(object)
            }
        } catch {
            failAll(error)
            onClose?(error)
        }
    }

    private func failAll(_ error: Error) {
        stateLock.lock()
        closedError = error
        let all = pending
        pending.removeAll()
        for (_, request) in all where request.result == nil {
            request.result = .failure(error)
        }
        stateLock.unlock()

        for (_, request) in all {
            request.semaphore.signal()
        }
    }
}
