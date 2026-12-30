import Foundation

public enum RuleTarget: Equatable, Sendable {
    /// Follows the user's currently selected default node (omitted target or `PROXY`).
    case defaultNode
    /// Built-in Clash/mihomo policy (`DIRECT`, `REJECT`, `REJECT-DROP`).
    case builtin(String)
    /// Explicitly pinned to a specific node name from the subscription.
    case node(String)

    public func resolved(defaultNode: String, availableNodes: Set<String>? = nil) -> (target: String, degradedFromNode: String?) {
        switch self {
        case .defaultNode:
            return (defaultNode, nil)
        case .builtin(let policy):
            return (policy, nil)
        case .node(let name):
            if let availableNodes, !availableNodes.contains(name) {
                return (defaultNode, name)
            }
            return (name, nil)
        }
    }
}

public struct ParsedRuleLine: Equatable, Sendable {
    public let lineNumber: Int
    public let kind: String
    public let payload: String
    public let target: RuleTarget
    public let option: String?

    public func ruleLine(defaultNode: String, availableNodes: Set<String>? = nil) -> (line: String, degradedFromNode: String?) {
        let resolution = target.resolved(defaultNode: defaultNode, availableNodes: availableNodes)
        if let option, !option.isEmpty {
            return ("\(kind),\(payload),\(resolution.target),\(option)", resolution.degradedFromNode)
        }
        return ("\(kind),\(payload),\(resolution.target)", resolution.degradedFromNode)
    }
}

public struct ResolvedRuleLines: Equatable, Sendable {
    public let lines: [String]
    public let fallbackPinnedNodes: [String]
}

public struct RuleSetDocument: Codable, Equatable, Sendable {
    /// Plain-text Clash rules (one per line, supports # comments). MATCH is appended automatically.
    public var rulesText: String
    /// Optional JavaScript source (`main(config)`) executed before compose; empty disables script.
    public var scriptSource: String
    /// Whether to include the active subscription's upstream rules (folded to DIRECT/REJECT/defaultNode)
    /// after the user's own custom rules.
    public var useUpstreamRules: Bool

    public init(rulesText: String = "", scriptSource: String = "", useUpstreamRules: Bool = true) {
        self.rulesText = rulesText
        self.scriptSource = scriptSource
        self.useUpstreamRules = useUpstreamRules
    }

    private enum CodingKeys: String, CodingKey {
        case rulesText
        case scriptSource
        case useUpstreamRules
        // Legacy v1 field for seamless migration.
        case rules
    }

    private struct LegacyRuleEntry: Codable {
        let kind: String
        let value: String
        let target: String
        let enabled: Bool
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.scriptSource = try c.decodeIfPresent(String.self, forKey: .scriptSource) ?? ""
        self.useUpstreamRules = try c.decodeIfPresent(Bool.self, forKey: .useUpstreamRules) ?? true
        if let text = try c.decodeIfPresent(String.self, forKey: .rulesText) {
            self.rulesText = text
        } else if let legacy = try c.decodeIfPresent([LegacyRuleEntry].self, forKey: .rules) {
            self.rulesText = legacy.map { entry in
                let prefix = entry.enabled ? "" : "# "
                return "\(prefix)\(entry.kind.uppercased()),\(entry.value),\(entry.target)"
            }.joined(separator: "\n")
        } else {
            self.rulesText = ""
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(rulesText, forKey: .rulesText)
        try c.encode(scriptSource, forKey: .scriptSource)
        try c.encode(useUpstreamRules, forKey: .useUpstreamRules)
    }
}

public struct RuleValidationIssue: Equatable, Sendable, Identifiable {
    public var id: String { "\(lineNumber.map(String.init) ?? "global"):\(message)" }
    public let lineNumber: Int?
    public let message: String

    public init(lineNumber: Int?, message: String) {
        self.lineNumber = lineNumber
        self.message = message
    }
}

public enum RuleWorkbenchError: Error, LocalizedError, CustomStringConvertible {
    case invalidRule(String)
    case rollbackFailed(String)

    public var description: String {
        switch self {
        case .invalidRule(let m), .rollbackFailed(let m): return m
        }
    }
    public var errorDescription: String? { description }
}

public final class RuleWorkbench: @unchecked Sendable {
    private let database: MaClashDatabase
    private let documentKey = "ruleWorkbench.document.v1"

    public static let commonKinds: [String] = [
        "DOMAIN", "DOMAIN-SUFFIX", "DOMAIN-KEYWORD", "DOMAIN-REGEX", "DOMAIN-WILDCARD",
        "IP-CIDR", "IP-CIDR6", "GEOIP", "GEOSITE", "IP-ASN",
        "PROCESS-NAME", "PROCESS-PATH", "DST-PORT", "SRC-PORT", "NETWORK", "RULE-SET",
        "URL-REGEX", "USER-AGENT", "AND", "OR", "NOT", "SUB-RULE", "SCRIPT",
    ]
    private static let allKinds: Set<String> = Set(commonKinds + [
        "SRC-GEOIP", "SRC-IP-ASN", "SRC-IP-CIDR", "IP-SUFFIX", "SRC-IP-SUFFIX",
        "IN-PORT", "DSCP", "PROCESS-NAME-REGEX", "PROCESS-PATH-REGEX",
        "PROCESS-NAME-WILDCARD", "PROCESS-PATH-WILDCARD", "UID", "IN-TYPE", "IN-USER",
        "IN-NAME", "REMATCH-NAME",
    ])
    public static let defaultNodeAliases: Set<String> = ["PROXY"]
    public static let builtinTargets: Set<String> = ["DIRECT", "REJECT", "REJECT-DROP"]
    private static let knownOptions: Set<String> = ["no-resolve", "src"]

    private static func classifyTarget(_ raw: String) -> RuleTarget {
        let upper = raw.uppercased()
        if defaultNodeAliases.contains(upper) {
            return .defaultNode
        }
        if builtinTargets.contains(upper) {
            return .builtin(upper)
        }
        return .node(raw)
    }

    public init(database: MaClashDatabase) { self.database = database }

    public func loadDocument() -> RuleSetDocument {
        guard let text = database.getSetting(documentKey), let data = text.data(using: .utf8),
              let doc = try? JSONDecoder().decode(RuleSetDocument.self, from: data) else {
            return RuleSetDocument()
        }
        return doc
    }

    public func saveDocument(_ doc: RuleSetDocument) throws {
        let data = try JSONEncoder().encode(doc)
        guard let text = String(data: data, encoding: .utf8) else {
            throw RuleWorkbenchError.invalidRule("无法编码规则文档")
        }
        try database.setSetting(documentKey, text)
    }

    /// Parses non-empty, non-comment lines into structured rules plus syntax issues.
    public static func parse(_ rulesText: String) -> (rules: [ParsedRuleLine], issues: [RuleValidationIssue]) {
        var rules: [ParsedRuleLine] = []
        var issues: [RuleValidationIssue] = []

        let lines = rulesText.components(separatedBy: .newlines)
        for (idx, rawLine) in lines.enumerated() {
            let lineNo = idx + 1
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("//") { continue }
            if line.hasPrefix("- ") {
                line = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            if line.isEmpty { continue }

            let parts = UpstreamRuleResolver.splitTopLevelCommas(line)
                .map { $0.trimmingCharacters(in: .whitespaces) }

            let kind = parts[0].uppercased()
            if kind == "MATCH" {
                issues.append(.init(lineNumber: lineNo, message: "MATCH 无需手写，规则模式末尾自动兜底直连（MATCH,DIRECT）"))
                continue
            }
            if !allKinds.contains(kind) {
                issues.append(.init(lineNumber: lineNo, message: "未知规则类型「\(parts[0])」"))
                continue
            }
            guard parts.count >= 2 else {
                issues.append(.init(lineNumber: lineNo, message: "格式应为 类型,匹配值[,目标][,选项]（例如 DOMAIN-SUFFIX,opencode.ai）"))
                continue
            }

            let option: String?
            let target: RuleTarget
            let payload: String

            if parts.count == 2 {
                // Omitted target defaults to the currently selected proxy node.
                payload = parts[1]
                target = .defaultNode
                option = nil
            } else if parts.count == 3 {
                if knownOptions.contains(parts[2].lowercased()) {
                    // Omitted target with trailing option (e.g. IP-CIDR,1.2.3.4/24,no-resolve).
                    payload = parts[1]
                    target = .defaultNode
                    option = parts[2].lowercased()
                } else {
                    payload = parts[1]
                    if parts[2].isEmpty {
                        issues.append(.init(lineNumber: lineNo, message: "目标节点为空（如需跟随当前节点请省略末尾逗号或填写 PROXY）"))
                        continue
                    }
                    target = classifyTarget(parts[2])
                    option = nil
                }
            } else if knownOptions.contains(parts.last!.lowercased()) {
                option = parts.last!.lowercased()
                let rawTarget = parts[parts.count - 2]
                if rawTarget.isEmpty {
                    issues.append(.init(lineNumber: lineNo, message: "目标节点为空（如需跟随当前节点请省略目标或填写 PROXY）"))
                    continue
                }
                target = classifyTarget(rawTarget)
                payload = parts[1..<(parts.count - 2)].joined(separator: ",")
            } else {
                option = nil
                let rawTarget = parts.last!
                if rawTarget.isEmpty {
                    issues.append(.init(lineNumber: lineNo, message: "目标节点为空（如需跟随当前节点请省略末尾逗号或填写 PROXY）"))
                    continue
                }
                target = classifyTarget(rawTarget)
                payload = parts[1..<(parts.count - 1)].joined(separator: ",")
            }

            if payload.isEmpty {
                issues.append(.init(lineNumber: lineNo, message: "规则匹配值为空"))
                continue
            }

            rules.append(ParsedRuleLine(
                lineNumber: lineNo,
                kind: kind,
                payload: payload,
                target: target,
                option: option
            ))
        }
        return (rules, issues)
    }

    public func validate(
        _ doc: RuleSetDocument,
        nodeNames: [String],
        allowMissingPinnedNodes: Bool = false
    ) -> [RuleValidationIssue] {
        let parsed = Self.parse(doc.rulesText)
        var issues = parsed.issues
        if !allowMissingPinnedNodes {
            let nodes = Set(nodeNames)
            for rule in parsed.rules {
                if case .node(let name) = rule.target, !nodes.contains(name) {
                    issues.append(.init(lineNumber: rule.lineNumber, message: "目标节点不存在：\(name)"))
                }
            }
        }
        return issues.sorted { ($0.lineNumber ?? Int.max) < ($1.lineNumber ?? Int.max) }
    }

    /// Custom user rule lines only (without MATCH), resolving `.defaultNode` and optionally
    /// degrading missing pinned nodes to `defaultNode`.
    public func customRuleLines(
        _ doc: RuleSetDocument,
        defaultNode: String,
        availableNodes: Set<String>? = nil
    ) -> ResolvedRuleLines {
        var lines: [String] = []
        var degraded: [String] = []
        var seenDegraded: Set<String> = []
        for rule in Self.parse(doc.rulesText).rules {
            let resolved = rule.ruleLine(defaultNode: defaultNode, availableNodes: availableNodes)
            lines.append(resolved.line)
            if let missing = resolved.degradedFromNode, seenDegraded.insert(missing).inserted {
                degraded.append(missing)
            }
        }
        return ResolvedRuleLines(lines: lines, fallbackPinnedNodes: degraded)
    }

    /// Active rule lines for compose: user rules + optional upstream rules + fixed final MATCH,DIRECT.
    public func resolvedRuleLines(
        _ doc: RuleSetDocument,
        upstreamRules: [String] = [],
        defaultNode: String,
        availableNodes: Set<String>? = nil
    ) -> ResolvedRuleLines {
        let user = customRuleLines(doc, defaultNode: defaultNode, availableNodes: availableNodes)
        let middle = doc.useUpstreamRules ? upstreamRules : []
        return ResolvedRuleLines(
            lines: user.lines + middle + ["MATCH,DIRECT"],
            fallbackPinnedNodes: user.fallbackPinnedNodes
        )
    }

    /// Active rule lines for compose: user rules + optional upstream rules + fixed final MATCH,DIRECT.
    public func ruleLines(_ doc: RuleSetDocument, upstreamRules: [String] = [], defaultNode: String) -> [String] {
        resolvedRuleLines(doc, upstreamRules: upstreamRules, defaultNode: defaultNode).lines
    }

    public static func activeRuleCount(_ rulesText: String) -> Int {
        parse(rulesText).rules.count
    }
}
