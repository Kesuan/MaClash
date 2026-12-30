import Foundation
import CoreSupervisor

public enum SubscriptionError: Error, LocalizedError, CustomStringConvertible {
    case notFound(String)
    case empty
    case invalidURL(String)
    case invalidResponse
    case noNodes
    case http(Int)

    public var description: String {
        switch self {
        case .notFound(let id): return "未找到订阅（\(id)）"
        case .empty: return "订阅内容为空"
        case .invalidURL(let url): return "仅支持 http:// 或 https:// 订阅链接（\(url)）"
        case .invalidResponse: return "订阅响应格式无效（非 UTF-8 文本）"
        case .noNodes: return "订阅中没有解析到可用节点"
        case .http(let code): return "订阅服务器返回 HTTP \(code)"
        }
    }
    public var errorDescription: String? { description }
}

/// Subscriptions are saved as raw YAML files; SQLite keeps metadata.
/// Activation turns a subscription into the **no-proxy-group** model:
/// source(yaml) --compose patch--> proxy-groups=[] , rules=[user rules..., optional upstream rules..., MATCH,DIRECT],
/// and keeps the built-in GLOBAL group synchronized to defaultNode for Global mode.
public final class SubscriptionWorkflow: @unchecked Sendable {
    public static let userAgent = "MaClash/0.1.1 (Clash; Mihomo)"

    public let supervisor: CoreSupervisor
    public let database: MaClashDatabase
    public let settings: SettingsStore
    public let profilesDirectory: String
    public let defaultTestURL: String

    public init(supervisor: CoreSupervisor, database: MaClashDatabase, settings: SettingsStore,
                profilesDirectory: String, defaultTestURL: String = "https://www.gstatic.com/generate_204") {
        self.supervisor = supervisor
        self.database = database
        self.settings = settings
        self.profilesDirectory = profilesDirectory
        self.defaultTestURL = defaultTestURL
    }

    public func profilePath(_ id: String) -> String {
        (profilesDirectory as NSString).appendingPathComponent("\(id).yaml")
    }

    private func writeSource(id: String, yaml: String) throws {
        try FileManager.default.createDirectory(atPath: profilesDirectory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let path = profilePath(id)
        try yaml.write(toFile: path, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    }

    private func validatedHTTPURL(_ urlString: String) throws -> URL {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              url.host != nil else {
            throw SubscriptionError.invalidURL(trimmed)
        }
        return url
    }

    private func downloadSubscription(from url: URL) async throws -> String {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw SubscriptionError.http(http.statusCode)
        }
        guard let yaml = String(data: data, encoding: .utf8) else {
            throw SubscriptionError.invalidResponse
        }
        guard !yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SubscriptionError.empty
        }
        return yaml
    }

    public func allProfiles() throws -> [ProfileRecord] { try database.listProfiles() }

    public func importFile(path: String, name: String? = nil) throws -> ProfileRecord {
        let yaml = try String(contentsOfFile: path, encoding: .utf8)
        guard !yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SubscriptionError.empty
        }
        let record = ProfileRecord(
            id: UUID().uuidString.lowercased(),
            name: name ?? (path as NSString).lastPathComponent,
            kind: "file",
            source: path,
            sourceYAML: yaml,
            createdAt: Date(),
            updatedAt: Date(),
            nodeCount: 0,
            defaultNode: nil,
            globalNode: nil,
            isSelected: false,
            lastError: nil
        )
        try writeSource(id: record.id, yaml: yaml)
        try database.saveProfile(record)
        return record
    }

    public func importURL(urlString: String, name: String? = nil) async throws -> ProfileRecord {
        let url = try validatedHTTPURL(urlString)
        let yaml = try await downloadSubscription(from: url)
        let record = ProfileRecord(
            id: UUID().uuidString.lowercased(),
            name: name ?? (url.host ?? "订阅"),
            kind: "url",
            source: url.absoluteString,
            sourceYAML: yaml,
            createdAt: Date(),
            updatedAt: Date(),
            nodeCount: 0,
            defaultNode: nil,
            globalNode: nil,
            isSelected: false,
            lastError: nil
        )
        try writeSource(id: record.id, yaml: yaml)
        try database.saveProfile(record)
        return record
    }

    @discardableResult
    public func refreshProfile(id: String) async throws -> ProfileRecord {
        guard var record = try allProfiles().first(where: { $0.id == id }) else {
            throw SubscriptionError.notFound(id)
        }
        do {
            let yaml: String
            if record.kind == "url" {
                let url = try validatedHTTPURL(record.source)
                yaml = try await downloadSubscription(from: url)
            } else {
                yaml = try String(contentsOfFile: record.source, encoding: .utf8)
                guard !yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw SubscriptionError.empty
                }
            }
            record.sourceYAML = yaml
            record.lastError = nil
            record.updatedAt = Date()
            try writeSource(id: record.id, yaml: yaml)
            try database.saveProfile(record)
            return record
        } catch {
            record.lastError = error.localizedDescription
            try? database.saveProfile(record)
            throw error
        }
    }

    public func rename(id: String, name: String) throws {
        guard var record = try allProfiles().first(where: { $0.id == id }) else { throw SubscriptionError.notFound(id) }
        record.name = name
        record.updatedAt = Date()
        try database.saveProfile(record)
    }

    public func delete(id: String) throws {
        try database.deleteProfile(id: id)
        try? FileManager.default.removeItem(atPath: profilePath(id))
    }

    public func select(id: String) throws {
        try database.selectProfile(id: id)
    }

    // MARK: - Nodes after an apply

    public func fetchProxyGroups() throws -> ProxyGroupsView {
        ProxyGroupsView(dictionary: try supervisor.request("proxy.groups"))
    }

    public func selectableNodes() throws -> [NodeSummary] { try fetchProxyGroups().selectableNodes }

    /// 1) apply raw source only to learn its nodes; 2) apply compose with no groups + MATCH,DIRECT.
    @discardableResult
    public func activate(profileID: String) throws -> ActivationResult {
        try activateInternal(profileID: profileID, ruleDocument: nil, allowMissingPinnedNodes: true)
    }

    /// Use the user's rule workbench document in the compose recipe.
    /// Pinned custom-rule nodes absent from the subscription automatically degrade to `defaultNode`.
    @discardableResult
    public func activate(profileID: String, ruleDocument: RuleSetDocument) throws -> ActivationResult {
        try activateInternal(profileID: profileID, ruleDocument: ruleDocument, allowMissingPinnedNodes: true)
    }

    /// Applies a candidate document (with strict node validation) and restores the last active document if rejected.
    public func activateAtomically(profileID: String, ruleDocument: RuleSetDocument,
                                   rollbackDocument: RuleSetDocument) throws -> ActivationResult {
        do {
            return try activateInternal(profileID: profileID, ruleDocument: ruleDocument, allowMissingPinnedNodes: false)
        } catch let originalError {
            do {
                _ = try activateInternal(profileID: profileID, ruleDocument: rollbackDocument, allowMissingPinnedNodes: true)
            } catch let rollbackError {
                throw RuleWorkbenchError.rollbackFailed(
                    "应用失败：\(originalError.localizedDescription)；恢复上一版也失败：\(rollbackError.localizedDescription)"
                )
            }
            throw originalError
        }
    }

    private func activateInternal(
        profileID: String,
        ruleDocument: RuleSetDocument?,
        allowMissingPinnedNodes: Bool
    ) throws -> ActivationResult {
        guard var record = try allProfiles().first(where: { $0.id == profileID }) else {
            throw SubscriptionError.notFound(profileID)
        }
        let path = profilePath(profileID)
        // Re-materialize YAML file if missing on disk while present in SQLite.
        if !FileManager.default.fileExists(atPath: path), !record.sourceYAML.isEmpty {
            try writeSource(id: record.id, yaml: record.sourceYAML)
        }

        // (a) Learn nodes by applying the source as-is. The subscription's groups do not become UI concepts.
        _ = try supervisor.request("config.apply", ["source": ["whole": ["path": path]]])
        let view = try fetchProxyGroups()
        let nodes = view.selectableNodes
        guard !nodes.isEmpty else { throw SubscriptionError.noNodes }

        let defaultNode: String
        if let existing = record.defaultNode, nodes.contains(where: { $0.name == existing }) {
            defaultNode = existing
        } else {
            defaultNode = nodes.map(\.name).sorted().first ?? nodes[0].name
        }

        // (b) Compose: no proxy-groups; rules = [user rules..., optional folded upstream rules..., MATCH,DIRECT].
        let nodeNames = Set(nodes.map(\.name))
        let shouldIncludeUpstream = ruleDocument?.useUpstreamRules ?? true
        let foldedUpstream: [String] = shouldIncludeUpstream
            ? UpstreamRuleResolver.foldRules(
                from: record.sourceYAML,
                groups: view.groups,
                nodeNames: nodeNames,
                defaultNode: defaultNode
            )
            : []

        var ruleLines = foldedUpstream + ["MATCH,DIRECT"]
        var fallbackPinnedNodes: [String] = []
        var composePatch: [[String: Any]] = [
            ["op": "replace", "path": "/proxy-groups", "value": [Any]()],
        ]
        if let ruleDocument {
            let workbench = RuleWorkbench(database: database)
            let issues = workbench.validate(
                ruleDocument,
                nodeNames: nodes.map(\.name),
                allowMissingPinnedNodes: allowMissingPinnedNodes
            )
            if !issues.isEmpty {
                let text = issues.map { issue in
                    if let line = issue.lineNumber { return "第 \(line) 行：\(issue.message)" }
                    return issue.message
                }.joined(separator: "；")
                throw RuleWorkbenchError.invalidRule(text)
            }
            let resolved = workbench.resolvedRuleLines(
                ruleDocument,
                upstreamRules: foldedUpstream,
                defaultNode: defaultNode,
                availableNodes: allowMissingPinnedNodes ? nodeNames : nil
            )
            ruleLines = resolved.lines
            fallbackPinnedNodes = resolved.fallbackPinnedNodes
        }
        composePatch.append(["op": "replace", "path": "/rules", "value": ruleLines])
        var simpleRecipe: [String: Any] = [
            "source": ["path": path, "inbounds": false, "system": false],
            "patch": composePatch,
        ]

        let scriptPath = (supervisor.configuration.homeDirectory as NSString).appendingPathComponent("script.js")
        if let ruleDocument, !ruleDocument.scriptSource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try ruleDocument.scriptSource.write(toFile: scriptPath, atomically: true, encoding: .utf8)
            simpleRecipe["script"] = scriptPath
        } else {
            try? FileManager.default.removeItem(atPath: scriptPath)
        }

        let applyResult = try supervisor.request("config.apply", ["source": ["compose": ["compose": simpleRecipe]]])
        let warnings = (applyResult["warnings"] as? [Any])?.count ?? 0
        let digest = applyResult["digest"] as? String

        // (c) Host-level defaults: mixedPort + mode + sync GLOBAL group so Global mode uses defaultNode.
        let patch: [String: Any] = ["mixedPort": settings.mixedPort, "mode": settings.mode]
        _ = try supervisor.request("config.patch", patch)
        _ = try? setGlobalNode(defaultNode)
        _ = try supervisor.request("engine.start")

        record.nodeCount = nodes.count
        record.defaultNode = defaultNode
        record.globalNode = defaultNode
        record.lastError = nil
        record.updatedAt = Date()
        try database.saveProfile(record)

        return ActivationResult(
            nodeCount: nodes.count,
            defaultNode: defaultNode,
            digest: digest,
            warnings: warnings,
            upstreamRuleCount: foldedUpstream.count,
            fallbackPinnedNodes: fallbackPinnedNodes
        )
    }

    public func setDefaultNode(_ name: String) throws {
        guard var record = try database.selectedProfile() else { throw SubscriptionError.notFound("selected") }
        record.defaultNode = name
        record.globalNode = name
        record.updatedAt = Date()
        try database.saveProfile(record)
        let document = RuleWorkbench(database: database).loadDocument()
        _ = try activate(profileID: record.id, ruleDocument: document)
    }

    public func setMode(_ mode: TunnelMode) throws -> Int {
        let result = try supervisor.request("config.patch", ["mode": mode.rawValue])
        settings.mode = mode.rawValue
        if mode == .global, let activeNode = try? database.selectedProfile()?.defaultNode {
            _ = try? setGlobalNode(activeNode)
        }
        return (result["seq"] as? NSNumber)?.intValue ?? 0
    }

    /// Updates local mixed-port immediately in settings and patches the live core if connected.
    @discardableResult
    public func setMixedPort(_ port: Int) throws -> Int {
        settings.mixedPort = port
        if case .connected = supervisor.phase {
            _ = try supervisor.request("config.patch", ["mixedPort": port])
            return try general().mixedPort
        }
        return port
    }

    public func startTunnel() throws -> [String: Any] {
        try supervisor.request("tun.start", ["source": ["kind": "device"]])
    }

    public func stopTunnel() throws {
        _ = try supervisor.request("tun.stop")
    }

    public func general() throws -> GeneralStateSnapshot {
        GeneralStateSnapshot(dictionary: try supervisor.request("config.general"))
    }

    @discardableResult
    public func setGlobalNode(_ name: String) throws -> Bool {
        let result = try supervisor.request("proxy.select", ["group": "GLOBAL", "proxy": name])
        return (result["changed"] as? Bool) ?? false
    }

    public func testDelay(node: String, timeoutMs: Int = 5000) throws -> DelayOutcome {
        let result = try supervisor.request(
            "delay.test",
            ["proxy": node, "url": defaultTestURL, "timeout": timeoutMs],
            timeoutMs: max(timeoutMs + 5000, 10_000)
        )
        return DelayOutcome(
            name: result["name"] as? String ?? node,
            url: result["url"] as? String ?? defaultTestURL,
            value: (result["value"] as? NSNumber)?.intValue ?? -2
        )
    }

    /// Tests all nodes with bounded concurrency and streams each outcome via `onProgress`.
    public func testAllDelays(
        nodes: [String],
        timeoutMs: Int = 3000,
        maxConcurrency: Int = 6,
        isCancelled: (@Sendable () -> Bool)? = nil,
        onProgress: (@Sendable (DelayOutcome) -> Void)? = nil
    ) -> [DelayOutcome] {
        guard !nodes.isEmpty else { return [] }
        let limit = max(1, min(maxConcurrency, nodes.count))
        let semaphore = DispatchSemaphore(value: limit)
        let group = DispatchGroup()
        let lock = NSLock()
        var results: [DelayOutcome] = []
        results.reserveCapacity(nodes.count)

        for name in nodes {
            if isCancelled?() == true { break }
            semaphore.wait()
            if isCancelled?() == true {
                semaphore.signal()
                break
            }
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer {
                    semaphore.signal()
                    group.leave()
                }
                guard let self, isCancelled?() != true else { return }
                let outcome = (try? self.testDelay(node: name, timeoutMs: timeoutMs))
                    ?? DelayOutcome(name: name, url: self.defaultTestURL, value: -2)
                lock.lock()
                results.append(outcome)
                lock.unlock()
                onProgress?(outcome)
            }
        }
        group.wait()
        return results
    }
}
