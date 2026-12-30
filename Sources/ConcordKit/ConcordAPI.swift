import Foundation

/// The fields of `core.hello` this host cares about.
public struct CoreHelloSummary: Equatable, Sendable {
    public let protocolVersion: Int
    public let methods: [String]
    public let serverImplementation: String
    public let serverVersion: String
    public let serverBuild: String
    public let features: [String: Bool]
    public let maxMessage: Int?
    public let maxBatchBytes: Int?

    public init(dictionary: [String: Any]) throws {
        guard let protocolVersion = (dictionary["protocol"] as? NSNumber)?.intValue else {
            throw WireError.protocolError("core.hello has no protocol version")
        }
        self.protocolVersion = protocolVersion
        self.methods = dictionary["methods"] as? [String] ?? []
        let server = dictionary["server"] as? [String: Any] ?? [:]
        self.serverImplementation = server["implementation"] as? String ?? ""
        self.serverVersion = server["version"] as? String ?? ""
        self.serverBuild = server["build"] as? String ?? ""
        self.features = dictionary["features"] as? [String: Bool] ?? [:]
        let limits = dictionary["limits"] as? [String: Any] ?? [:]
        self.maxMessage = (limits["maxMessage"] as? NSNumber)?.intValue
        self.maxBatchBytes = (limits["maxBatchBytes"] as? NSNumber)?.intValue
    }

    public func supports(_ method: String) -> Bool { methods.contains(method) }
}

public struct EngineFault: Equatable, Sendable {
    public let service: String
    public let reason: String
    public let message: String
}

public struct EngineStateSnapshot: Equatable, Sendable {
    public let state: String
    public let faults: [EngineFault]
}

public extension ConcordRPCClient {
    /// `core.hello` must be the first request on a connection. We speak protocol 1.
    func hello(clientName: String = "MaClash", clientVersion: String = "0.1.0") throws -> CoreHelloSummary {
        let result = try request("core.hello", [
            "protocol": ["min": 1, "max": 1],
            "client": ["name": clientName, "version": clientVersion],
        ])
        let summary = try CoreHelloSummary(dictionary: result)
        guard summary.protocolVersion == 1 else {
            throw WireError.protocolError("core speaks protocol \(summary.protocolVersion), not 1")
        }
        return summary
    }

    func coreInit(home: String) throws -> [String: Any] {
        try request("core.init", ["home": home])
    }

    /// Apply a whole profile file (source: {whole: {path}}).
    func configApply(wholePath: String) throws -> [String: Any] {
        try request("config.apply", ["source": ["whole": ["path": wholePath]]])
    }

    func engineStart() throws -> [String: Any] { try request("engine.start") }
    func engineStop() throws -> [String: Any] { try request("engine.stop") }
    func engineState(credit: Int = 20) throws -> EngineStateSnapshot {
        let result = try request("engine.state", ["credit": credit])
        let snapshot = result["snapshot"] as? [String: Any] ?? [:]
        let faults = (snapshot["faults"] as? [[String: Any]] ?? []).map {
            EngineFault(
                service: $0["service"] as? String ?? "",
                reason: $0["reason"] as? String ?? "",
                message: $0["message"] as? String ?? ""
            )
        }
        return EngineStateSnapshot(state: snapshot["state"] as? String ?? "unknown", faults: faults)
    }

    func trafficWatch(intervalMs: Int = 1000, credit: Int = 50) throws -> [String: Any] {
        try request("traffic.watch", ["intervalMs": intervalMs, "credit": credit])
    }
}
