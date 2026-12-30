import Foundation

public enum TunnelMode: String, CaseIterable, Sendable {
    case rule, global, direct
}

public struct NodeSummary: Equatable, Sendable {
    public let name: String
    public let type: String
    public let provider: String?

    public init(name: String, type: String, provider: String? = nil) {
        self.name = name; self.type = type; self.provider = provider
    }
}

public struct ProxyGroupSummary: Equatable, Sendable {
    public let name: String
    public let type: String
    public let now: String?
    public let all: [String]

    public init(name: String, type: String, now: String? = nil, all: [String] = []) {
        self.name = name
        self.type = type
        self.now = now
        self.all = all
    }
}

public struct ProxyGroupsView: Equatable, Sendable {
    public let nodes: [NodeSummary]
    public let groups: [ProxyGroupSummary]
    public let groupNames: [String]

    public init(dictionary: [String: Any]) {
        let rawNodes = dictionary["nodes"] as? [[String: Any]] ?? []
        self.nodes = rawNodes.compactMap { item in
            guard let name = item["name"] as? String, let type = item["type"] as? String else { return nil }
            return NodeSummary(name: name, type: type, provider: item["provider"] as? String)
        }
        let rawGroups = dictionary["groups"] as? [[String: Any]] ?? []
        self.groups = rawGroups.compactMap { item in
            guard let name = item["name"] as? String else { return nil }
            return ProxyGroupSummary(
                name: name,
                type: item["type"] as? String ?? "",
                now: item["now"] as? String,
                all: item["all"] as? [String] ?? []
            )
        }
        self.groupNames = self.groups.map(\.name)
    }

    /// Nodes a user should see: not the built-in policy names (crates/config/src/builtin.rs).
    public var selectableNodes: [NodeSummary] {
        let reserved: Set<String> = [
            "DIRECT", "REJECT", "REJECT-DROP", "PASS", "PASS-RULE", "COMPATIBLE", "GLOBAL",
            "REJECT-NO-DROP", "REJECT-TINYGIF", "REJECT-IMG", "REJECT-DICT", "REJECT-ARRAY",
            "REJECT-200", "REJECT-VIDEO",
        ]
        return nodes.filter { !reserved.contains($0.name) }
    }
}

public struct GeneralStateSnapshot: Equatable, Sendable {
    public let seq: Int
    public let mixedPort: Int
    public let mode: TunnelMode
    public let allowLan: Bool

    public init(dictionary: [String: Any]) {
        self.seq = (dictionary["seq"] as? NSNumber)?.intValue ?? 0
        self.mixedPort = (dictionary["mixedPort"] as? NSNumber)?.intValue ?? 0
        self.mode = TunnelMode(rawValue: dictionary["mode"] as? String ?? "rule") ?? .rule
        self.allowLan = dictionary["allowLan"] as? Bool ?? false
    }
}

public struct DelayOutcome: Equatable, Sendable {
    public let name: String
    public let url: String
    public let value: Int

    /// delay.test: positive milliseconds, -1 timeout, -2 failure.
    public var isSuccess: Bool { value > 0 }
}

public struct ComposeApplySummary: Equatable, Sendable {
    public let warnings: Int
    public let digest: String?
    public let composeRemoved: [String]
}

public struct ActivationResult: Equatable, Sendable {
    public let nodeCount: Int
    public let defaultNode: String
    public let digest: String?
    public let warnings: Int
    public let upstreamRuleCount: Int
    /// Pinned custom-rule node names that were missing in the active subscription
    /// and automatically degraded to `defaultNode` during activation.
    public let fallbackPinnedNodes: [String]

    public init(
        nodeCount: Int,
        defaultNode: String,
        digest: String?,
        warnings: Int,
        upstreamRuleCount: Int = 0,
        fallbackPinnedNodes: [String] = []
    ) {
        self.nodeCount = nodeCount
        self.defaultNode = defaultNode
        self.digest = digest
        self.warnings = warnings
        self.upstreamRuleCount = upstreamRuleCount
        self.fallbackPinnedNodes = fallbackPinnedNodes
    }
}
