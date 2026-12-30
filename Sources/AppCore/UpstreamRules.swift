import Foundation

/// Extracts upstream `rules:` from a subscription YAML and folds proxy-group targets
/// into MaClash's group-less model (`DIRECT`, `REJECT`, or the active `defaultNode`).
public enum UpstreamRuleResolver {
    private static let directPolicies: Set<String> = ["DIRECT", "PASS", "PASS-RULE"]
    private static let rejectPolicies: Set<String> = [
        "REJECT", "REJECT-DROP", "REJECT-NO-DROP", "REJECT-TINYGIF",
        "REJECT-IMG", "REJECT-DICT", "REJECT-ARRAY", "REJECT-200", "REJECT-VIDEO",
    ]
    private static let trailingRuleOptions: Set<String> = ["no-resolve", "src"]

    /// Counts non-MATCH rule items declared under the top-level `rules:` key.
    public static func countUpstreamRules(in yaml: String) -> Int {
        extractRawRules(from: yaml).count
    }

    /// Extracts raw Clash rule lines under the top-level `rules:` YAML key, skipping `MATCH`.
    public static func extractRawRules(from yaml: String) -> [String] {
        var inRules = false
        var out: [String] = []

        for rawLine in yaml.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if !inRules {
                if !rawLine.isEmpty && !rawLine.first!.isWhitespace && !trimmed.hasPrefix("#") {
                    if let colon = trimmed.firstIndex(of: ":") {
                        let key = trimmed[..<colon].trimmingCharacters(in: .whitespaces)
                        if key == "rules" {
                            inRules = true
                        }
                    }
                }
                continue
            }

            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            // Any non-indented non-sequence key ends the `rules:` section.
            if !rawLine.first!.isWhitespace && !trimmed.hasPrefix("-") {
                break
            }

            guard trimmed.hasPrefix("-") else { continue }
            var item = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
            item = stripYAMLCommentAndQuotes(item)
            if item.isEmpty { continue }

            let fields = splitTopLevelCommas(item)
            guard let kind = fields.first?.trimmingCharacters(in: .whitespaces).uppercased(),
                  !kind.isEmpty, kind != "MATCH" else {
                continue
            }
            out.append(item)
        }
        return out
    }

    /// Resolves every proxy-group name to `DIRECT`, `REJECT`/`REJECT-DROP`, or `defaultNode`
    /// by following each group's primary selection (`now` or `all[0]`) with cycle detection.
    public static func resolveGroupTargets(
        groups: [ProxyGroupSummary],
        defaultNode: String
    ) -> [String: String] {
        let groupMap = Dictionary(uniqueKeysWithValues: groups.map { ($0.name, $0) })
        var resolved: [String: String] = [:]

        func resolve(_ name: String, visited: Set<String>) -> String {
            let upper = name.uppercased()
            if directPolicies.contains(upper) { return upper }
            if rejectPolicies.contains(upper) { return upper == "REJECT-DROP" ? "REJECT-DROP" : "REJECT" }
            if let cached = resolved[name] { return cached }
            guard let group = groupMap[name], !visited.contains(name) else {
                return defaultNode
            }
            guard let primary = (group.now?.isEmpty == false ? group.now : group.all.first), !primary.isEmpty else {
                return defaultNode
            }
            var nextVisited = visited
            nextVisited.insert(name)
            let target = resolve(primary, visited: nextVisited)
            resolved[name] = target
            return target
        }

        for group in groups where group.name != "GLOBAL" {
            resolved[group.name] = resolve(group.name, visited: [])
        }
        return resolved
    }

    /// Extracts upstream rules from YAML and rewrites every rule's target so that
    /// no proxy-groups are required when composing the final config.
    public static func foldRules(
        from yaml: String,
        groups: [ProxyGroupSummary],
        nodeNames: Set<String>,
        defaultNode: String
    ) -> [String] {
        let rawRules = extractRawRules(from: yaml)
        guard !rawRules.isEmpty else { return [] }
        let groupTargets = resolveGroupTargets(groups: groups, defaultNode: defaultNode)

        var folded: [String] = []
        folded.reserveCapacity(rawRules.count)

        for rule in rawRules {
            var fields = splitTopLevelCommas(rule).map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count >= 3 else { continue }

            let targetIndex: Int
            if fields.count >= 4, trailingRuleOptions.contains(fields.last!.lowercased()) {
                targetIndex = fields.count - 2
            } else {
                targetIndex = fields.count - 1
            }

            let originalTarget = fields[targetIndex]
            fields[targetIndex] = mapTarget(
                originalTarget,
                groupTargets: groupTargets,
                nodeNames: nodeNames,
                defaultNode: defaultNode
            )
            folded.append(fields.joined(separator: ","))
        }
        return folded
    }

    private static func mapTarget(
        _ original: String,
        groupTargets: [String: String],
        nodeNames: Set<String>,
        defaultNode: String
    ) -> String {
        let upper = original.uppercased()
        if directPolicies.contains(upper) { return upper }
        if rejectPolicies.contains(upper) { return upper == "REJECT-DROP" ? "REJECT-DROP" : "REJECT" }
        if let mapped = groupTargets[original] { return mapped }
        if nodeNames.contains(original) { return original }
        return defaultNode
    }

    /// Splits a Clash rule line on commas outside parentheses `(...)` and braces `{...}`
    /// so `AND`/`OR`/`NOT` and regex quantifiers like `{1,3}` stay intact.
    internal static func splitTopLevelCommas(_ line: String) -> [String] {
        var result: [String] = []
        var current = ""
        var parenDepth = 0
        var braceDepth = 0
        for ch in line {
            switch ch {
            case "(":
                parenDepth += 1
                current.append(ch)
            case ")":
                parenDepth = max(0, parenDepth - 1)
                current.append(ch)
            case "{":
                braceDepth += 1
                current.append(ch)
            case "}":
                braceDepth = max(0, braceDepth - 1)
                current.append(ch)
            case "," where parenDepth == 0 && braceDepth == 0:
                result.append(current)
                current = ""
            default:
                current.append(ch)
            }
        }
        result.append(current)
        return result
    }

    private static func stripYAMLCommentAndQuotes(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespaces)
        if s.isEmpty { return "" }

        if s.hasPrefix("'") {
            if let end = s.dropFirst().firstIndex(of: "'") {
                return String(s[s.index(after: s.startIndex)..<end]).trimmingCharacters(in: .whitespaces)
            }
        } else if s.hasPrefix("\"") {
            if let end = s.dropFirst().firstIndex(of: "\"") {
                return String(s[s.index(after: s.startIndex)..<end]).trimmingCharacters(in: .whitespaces)
            }
        }

        // Strip unquoted trailing `# comment` (preceded by whitespace).
        var cleaned = s
        if let range = cleaned.range(of: " #") {
            cleaned = String(cleaned[..<range.lowerBound])
        } else if let range = cleaned.range(of: "\t#") {
            cleaned = String(cleaned[..<range.lowerBound])
        }
        return cleaned.trimmingCharacters(in: .whitespaces)
    }
}
