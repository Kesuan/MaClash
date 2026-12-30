import Foundation
import AppKit
import Combine
import CoreSupervisor
import ConcordKit
import AppCore

struct FeedbackItem: Equatable, Identifiable {
    enum Kind: Equatable {
        case info
        case success
        case warning
        case error
    }

    let id = UUID()
    let kind: Kind
    let text: String
}

private final class AtomicCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var phase: CorePhase = .idle
    @Published private(set) var lastError: String?
    @Published private(set) var feedback: FeedbackItem?

    // Granular busy flags.
    @Published private(set) var isConnectionBusy = false
    @Published private(set) var isSystemProxyBusy = false
    @Published private(set) var isTunnelBusy = false
    @Published private(set) var isProfileBusy = false
    @Published private(set) var isLoadingNodes = false
    @Published private(set) var isNodeSwitching = false
    @Published private(set) var isRuleApplying = false
    @Published private(set) var profileActionID: String?

    // Subscriptions, flat nodes, mode, and traffic capture state.
    @Published private(set) var profiles: [ProfileRecord] = []
    @Published private(set) var nodes: [NodeSummary] = []
    @Published private(set) var selectedProfileID: String?
    @Published private(set) var defaultNode: String?
    @Published private(set) var mode: TunnelMode = .rule
    @Published private(set) var activeMixedPort: Int?
    @Published private(set) var savedMixedPort: Int = 7890
    @Published private(set) var systemProxyEnabled = false
    @Published private(set) var tunnelEnabled = false
    @Published private(set) var delayValues: [String: Int] = [:]
    @Published private(set) var testingNodes: Set<String> = []
    @Published private(set) var isTestingAll = false
    @Published private(set) var delayProgressCompleted = 0
    @Published private(set) var delayProgressTotal = 0

    // TUN helper service state.
    @Published private(set) var tunnelServiceStatus = "unknown"
    @Published private(set) var tunnelMessage: String?
    let tunnelServiceController = TunnelServiceController()
    let tunnelHelperClient = TunnelHelperClient()

    // Plain-text rules + optional JS script.
    @Published private(set) var ruleDocument = RuleSetDocument()
    @Published private(set) var ruleDraft = RuleSetDocument()
    @Published private(set) var ruleValidationIssues: [RuleValidationIssue] = []
    let ruleWorkbench: RuleWorkbench?

    let supervisor: CoreSupervisor
    let database: MaClashDatabase?
    let settings: SettingsStore?
    let workflow: SubscriptionWorkflow?
    let systemProxy: SystemProxyManager

    // Remembers preferred capture combination across Master Switch toggles.
    private var preferredSystemProxy = true
    private var preferredTunnel = false
    private var suppressPhaseReactions = false
    private var didPerformLaunchRecovery = false
    private var feedbackClearTask: Task<Void, Never>?
    private var delayCancelFlag: AtomicCancelFlag?

    init(configuration: CoreSupervisorConfiguration? = nil) {
        let config = configuration ?? CoreSupervisorConfiguration(
            corePath: MaClashPaths.defaultCorePath,
            homeDirectory: MaClashPaths.homeDirectory,
            socketDirectory: MaClashPaths.socketDirectory
        )
        self.supervisor = CoreSupervisor(configuration: config)

        let database = try? MaClashDatabase(path: MaClashPaths.databasePath)
        self.database = database
        let settings = database.map { SettingsStore(database: $0) }
        self.settings = settings
        if let database, let settings {
            self.workflow = SubscriptionWorkflow(
                supervisor: self.supervisor,
                database: database,
                settings: settings,
                profilesDirectory: MaClashPaths.profilesDirectory
            )
        } else {
            self.workflow = nil
        }
        self.systemProxy = SystemProxyManager(snapshotPath: MaClashPaths.systemProxySnapshotPath)
        self.ruleWorkbench = database.map { RuleWorkbench(database: $0) }

        self.supervisor.onPhaseChange = { [weak self] newPhase in
            Task { @MainActor [weak self] in
                self?.handleCorePhaseChange(newPhase)
            }
        }

        refreshFromStore()
        tunnelServiceStatus = tunnelServiceController.statusText
        performLaunchCrashRecoveryIfNeeded()
    }

    // MARK: - Computed Presentation State

    var hasUnsavedRuleChanges: Bool {
        ruleDraft != ruleDocument
    }

    var activeRuleCount: Int {
        RuleWorkbench.activeRuleCount(ruleDocument.rulesText)
    }

    var upstreamRuleCount: Int {
        guard let yaml = activeProfile?.sourceYAML, !yaml.isEmpty else { return 0 }
        return UpstreamRuleResolver.countUpstreamRules(in: yaml)
    }

    var hasScript: Bool {
        !ruleDocument.scriptSource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var helloSummary: CoreHelloSummary? {
        if case .connected(let summary) = phase { return summary }
        return nil
    }

    var isConnected: Bool {
        if case .connected = phase { return true }
        return false
    }

    var isCapturing: Bool {
        systemProxyEnabled || tunnelEnabled
    }

    /// Unified Master Switch state: ON iff core is connected and actively capturing traffic.
    var isMasterOn: Bool {
        isConnected && isCapturing
    }

    var isTransitioning: Bool {
        isConnectionBusy || isSystemProxyBusy || isTunnelBusy
    }

    var displayPhase: CorePhase {
        if case .failed = phase { return phase }
        if isTransitioning { return .starting }
        if isMasterOn { return .connected(helloSummary ?? emptyHello) }
        return .idle
    }

    private var emptyHello: CoreHelloSummary {
        // Fallback placeholder only used when displayPhase is evaluated during state transition.
        (try? CoreHelloSummary(dictionary: ["protocol": 1]))!
    }

    var effectivePort: Int {
        activeMixedPort ?? savedMixedPort
    }

    var statusTitle: String {
        if case .failed = phase { return "连接失败" }
        if isConnectionBusy { return isMasterOn ? "正在断开…" : "正在连接…" }
        if isTunnelBusy { return "切换虚拟网卡…" }
        if isMasterOn { return "已连接" }
        if profiles.isEmpty { return "未导入订阅" }
        return "未连接"
    }

    var statusSubtitle: String {
        if case .failed(let message) = phase { return message }
        if profiles.isEmpty { return "粘贴订阅链接即可开始" }
        if isMasterOn {
            let captureLabel: String
            switch (systemProxyEnabled, tunnelEnabled) {
            case (true, true): captureLabel = "系统代理 + TUN"
            case (true, false): captureLabel = "系统代理"
            case (false, true): captureLabel = "虚拟网卡"
            case (false, false): captureLabel = "待接管"
            }
            return "\(modeTitle) · \(captureLabel) · 127.0.0.1:\(String(effectivePort))"
        }
        return "\(modeTitle)模式 · \(defaultNode ?? "点击开关开始连接")"
    }

    var modeTitle: String {
        Self.modeName(for: mode)
    }

    var activeProfile: ProfileRecord? {
        profiles.first(where: { $0.id == selectedProfileID })
    }

    var isTunnelServiceInstalled: Bool {
        tunnelServiceStatus == TunnelServiceStatus.installed.rawValue
    }

    var tunnelServiceNeedsUpdate: Bool {
        tunnelServiceStatus == TunnelServiceStatus.needsUpdate.rawValue
    }

    var tunnelStatusTitle: String {
        if tunnelEnabled { return "已开启" }
        switch tunnelServiceStatus {
        case TunnelServiceStatus.notInstalled.rawValue: return "未安装"
        case TunnelServiceStatus.needsUpdate.rawValue: return "需更新"
        case TunnelServiceStatus.installed.rawValue: return "已就绪"
        default: return "未知"
        }
    }

    var ruleValidationMessage: String? {
        guard !ruleValidationIssues.isEmpty else { return nil }
        return ruleValidationIssues.map { issue in
            if let line = issue.lineNumber { return "第 \(line) 行：\(issue.message)" }
            return issue.message
        }.joined(separator: "\n")
    }

    var shellProxyCommand: String {
        let p = String(effectivePort)
        return "export https_proxy=http://127.0.0.1:\(p) http_proxy=http://127.0.0.1:\(p) all_proxy=socks5://127.0.0.1:\(p)"
    }

    // MARK: - Feedback & Utilities

    func showFeedback(_ text: String, kind: FeedbackItem.Kind = .info, autoDismiss: Bool? = nil) {
        feedbackClearTask?.cancel()
        let item = FeedbackItem(kind: kind, text: text)
        feedback = item
        let shouldAutoDismiss = autoDismiss ?? (kind == .info || kind == .success)
        if shouldAutoDismiss {
            feedbackClearTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(3.5))
                guard !Task.isCancelled, self?.feedback?.id == item.id else { return }
                self?.feedback = nil
            }
        }
    }

    func dismissFeedback() {
        feedbackClearTask?.cancel()
        feedback = nil
    }

    func copyProxyShellCommand() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(shellProxyCommand, forType: .string)
        showFeedback("已复制终端代理命令（端口 \(String(effectivePort))）", kind: .success)
    }

    // MARK: - Lifecycle & Crash Recovery

    private func performLaunchCrashRecoveryIfNeeded() {
        guard !didPerformLaunchRecovery else { return }
        didPerformLaunchRecovery = true

        // Clean up any leftover macOS system proxy from a prior crash.
        if settings?.systemProxyEnabled == true {
            let proxy = systemProxy
            let settingsStore = settings
            Task.detached(priority: .userInitiated) {
                _ = try? proxy.restoreLast()
                settingsStore?.systemProxyEnabled = false
                await MainActor.run { [weak self] in
                    self?.systemProxyEnabled = false
                    self?.showFeedback("已自动恢复上次异常退出的系统代理", kind: .warning)
                }
            }
        }

        // Preload node list for the selected profile in the background if available.
        if let id = selectedProfileID {
            Task { await preloadNodesIfNeeded(profileID: id) }
        }
    }

    /// Quietly warms up node metadata when launching with an existing subscription without capturing traffic yet.
    private func preloadNodesIfNeeded(profileID: String) async {
        guard let workflow, nodes.isEmpty, !isConnectionBusy else { return }
        isLoadingNodes = true
        defer { isLoadingNodes = false }
        let sup = supervisor
        let document = ruleDocument
        do {
            let loaded = try await Task.detached(priority: .utility) { () throws -> (ActivationResult, [NodeSummary], GeneralStateSnapshot) in
                _ = try sup.start()
                let res = try workflow.activate(profileID: profileID, ruleDocument: document)
                let nodes = try workflow.selectableNodes()
                let general = try workflow.general()
                sup.stop()
                return (res, nodes, general)
            }.value
            nodes = loaded.1
            defaultNode = loaded.0.defaultNode
            mode = loaded.2.mode
            profiles = (try? workflow.allProfiles()) ?? profiles
        } catch {
            // Non-fatal on cold launch; user can connect or refresh subscription directly.
        }
    }

    private func handleCorePhaseChange(_ newPhase: CorePhase) {
        phase = newPhase
        guard !suppressPhaseReactions else { return }
        if case .failed(let message) = newPhase {
            lastError = message
            tunnelEnabled = false
            activeMixedPort = nil
            if settings?.systemProxyEnabled == true || systemProxyEnabled {
                let proxy = systemProxy
                let settingsStore = settings
                Task.detached(priority: .userInitiated) {
                    _ = try? proxy.restoreLast()
                    settingsStore?.systemProxyEnabled = false
                    await MainActor.run { [weak self] in
                        self?.systemProxyEnabled = false
                    }
                }
            }
        } else if case .connected = newPhase {
            lastError = nil
        }
    }

    func refreshFromStore() {
        guard let workflow else { return }
        let loadedRules = ruleWorkbench?.loadDocument() ?? RuleSetDocument()
        let hadUnsaved = hasUnsavedRuleChanges
        ruleDocument = loadedRules
        if !hadUnsaved { ruleDraft = loadedRules }
        profiles = (try? workflow.allProfiles()) ?? []
        selectedProfileID = profiles.first(where: { $0.isSelected })?.id ?? profiles.first?.id
        defaultNode = profiles.first(where: { $0.id == selectedProfileID })?.defaultNode
        if let settings {
            mode = TunnelMode(rawValue: settings.mode) ?? .rule
            savedMixedPort = settings.mixedPort
            systemProxyEnabled = settings.systemProxyEnabled
        }
    }

    func shutdown() {
        delayCancelFlag?.cancel()
        if tunnelEnabled { _ = try? workflow?.stopTunnel() }
        if (settings?.systemProxyEnabled == true || systemProxyEnabled), let settings {
            _ = try? systemProxy.restoreLast()
            settings.systemProxyEnabled = false
        }
        supervisor.stop()
    }

    // MARK: - Unified Master Switch & Capture Controls

    func setMasterEnabled(_ enabled: Bool) {
        if enabled {
            Task { await connectAndCaptureAsync() }
        } else {
            Task { await disconnectAsync() }
        }
    }

    func toggleMaster() {
        setMasterEnabled(!isMasterOn)
    }

    func connectAndCaptureAsync() async {
        guard !isConnectionBusy, let workflow, let settings else { return }
        guard let profileID = selectedProfileID ?? profiles.first?.id else {
            showFeedback("请先导入一份订阅链接", kind: .warning)
            return
        }

        // Guarantee at least one capture method turns on when flipping the Master Switch ON.
        var wantSystemProxy = preferredSystemProxy
        var wantTunnel = preferredTunnel && tunnelServiceController.isInstalled
        if !wantSystemProxy && !wantTunnel {
            wantSystemProxy = true
            preferredSystemProxy = true
        }

        isConnectionBusy = true
        suppressPhaseReactions = true
        lastError = nil
        let document = ruleDocument
        let sup = supervisor
        let helper = tunnelHelperClient
        let controller = tunnelServiceController
        let proxy = systemProxy

        do {
            if wantTunnel {
                let readiness = try await Task.detached(priority: .userInitiated) {
                    try controller.ensureReady(client: helper)
                }.value
                tunnelServiceStatus = controller.statusText
                if case .userCanceled = readiness {
                    wantTunnel = false
                    if !wantSystemProxy {
                        isConnectionBusy = false
                        suppressPhaseReactions = false
                        showFeedback("已取消管理员授权", kind: .info)
                        return
                    }
                }
            }

            let useTunnel = wantTunnel
            let useSystemProxy = wantSystemProxy
            let outcome = try await Task.detached(priority: .userInitiated) { () throws -> (ActivationResult, [NodeSummary], GeneralStateSnapshot, Bool, Bool) in
                if sup.phase != .idle { sup.stop() }
                _ = try sup.start(externalController: useTunnel ? helper : nil)
                let result = try workflow.activate(profileID: profileID, ruleDocument: document)
                let nodes = try workflow.selectableNodes()
                let general = try workflow.general()

                var tunActive = false
                if useTunnel {
                    _ = try workflow.startTunnel()
                    tunActive = true
                }
                var sysActive = false
                if useSystemProxy {
                    try proxy.enable(port: general.mixedPort)
                    settings.systemProxyEnabled = true
                    sysActive = true
                }
                return (result, nodes, general, sysActive, tunActive)
            }.value

            selectedProfileID = profileID
            defaultNode = outcome.0.defaultNode
            nodes = outcome.1
            mode = outcome.2.mode
            activeMixedPort = outcome.2.mixedPort
            systemProxyEnabled = outcome.3
            tunnelEnabled = outcome.4
            profiles = (try? workflow.allProfiles()) ?? profiles
            suppressPhaseReactions = false
            isConnectionBusy = false
            if let notice = pinnedFallbackNotice(for: outcome.0) {
                showFeedback(notice, kind: .warning)
            }
        } catch {
            await Task.detached(priority: .userInitiated) {
                _ = try? proxy.restoreLast()
                settings.systemProxyEnabled = false
                sup.stop()
            }.value
            systemProxyEnabled = false
            tunnelEnabled = false
            activeMixedPort = nil
            suppressPhaseReactions = false
            isConnectionBusy = false
            lastError = error.localizedDescription
            showFeedback("连接失败：\(error.localizedDescription)", kind: .error)
        }
    }

    func disconnectAsync() async {
        guard !isConnectionBusy else { return }
        if isCapturing {
            preferredSystemProxy = systemProxyEnabled
            preferredTunnel = tunnelEnabled
        }

        isConnectionBusy = true
        suppressPhaseReactions = true
        let wasTunnel = tunnelEnabled
        let wf = workflow
        let settingsStore = settings
        let proxy = systemProxy
        let proxyOn = systemProxyEnabled || settingsStore?.systemProxyEnabled == true
        let sup = supervisor

        await Task.detached(priority: .userInitiated) {
            if wasTunnel { _ = try? wf?.stopTunnel() }
            if proxyOn {
                _ = try? proxy.restoreLast()
                settingsStore?.systemProxyEnabled = false
            }
            sup.stop()
        }.value

        tunnelEnabled = false
        systemProxyEnabled = false
        activeMixedPort = nil
        suppressPhaseReactions = false
        isConnectionBusy = false
    }

    func toggleSystemProxy() {
        guard let settings, !isSystemProxyBusy, !isConnectionBusy else { return }
        guard selectedProfileID != nil || !profiles.isEmpty else {
            showFeedback("请先导入一份订阅链接", kind: .warning)
            return
        }

        // Turning System Proxy ON while Master is OFF -> boot directly with System Proxy ON.
        if !systemProxyEnabled && !isConnected {
            preferredSystemProxy = true
            preferredTunnel = false
            Task { await connectAndCaptureAsync() }
            return
        }

        // Turning System Proxy OFF when TUN is also OFF -> cleanly disconnect Master Switch.
        if systemProxyEnabled && !tunnelEnabled {
            preferredSystemProxy = true
            Task { await disconnectAsync() }
            return
        }

        isSystemProxyBusy = true
        let enabling = !systemProxyEnabled
        let targetPort = effectivePort
        let proxy = systemProxy

        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    if enabling {
                        try proxy.enable(port: targetPort)
                        settings.systemProxyEnabled = true
                    } else {
                        _ = try proxy.restoreLast()
                        settings.systemProxyEnabled = false
                    }
                }.value
                systemProxyEnabled = enabling
                preferredSystemProxy = enabling
                showFeedback(enabling ? "系统代理已开启" : "系统代理已关闭", kind: .success)
            } catch {
                showFeedback("系统代理失败：\(error.localizedDescription)", kind: .error)
            }
            isSystemProxyBusy = false
        }
    }

    func setTUNEnabled(_ enabled: Bool) {
        guard !isTunnelBusy, !isConnectionBusy else { return }
        guard let id = selectedProfileID ?? profiles.first?.id, let workflow else {
            showFeedback("请先导入一份订阅链接", kind: .warning)
            return
        }
        if !enabled && !tunnelEnabled { return }

        // Turning TUN OFF while System Proxy is also OFF -> cleanly disconnect Master Switch.
        if !enabled && !systemProxyEnabled {
            preferredTunnel = true
            Task { await disconnectAsync() }
            return
        }

        isTunnelBusy = true
        suppressPhaseReactions = true
        let wasTunnel = tunnelEnabled
        let keepSystemProxy = systemProxyEnabled
        let document = ruleDocument
        let helper = tunnelHelperClient
        let controller = tunnelServiceController
        let settingsStore = settings
        let proxy = systemProxy
        let sup = supervisor

        Task {
            do {
                if enabled {
                    let readiness = try await Task.detached(priority: .userInitiated) { () throws -> TunnelHelperReadiness in
                        try controller.ensureReady(client: helper)
                    }.value
                    if case .userCanceled = readiness {
                        tunnelServiceStatus = controller.statusText
                        isTunnelBusy = false
                        suppressPhaseReactions = false
                        tunnelMessage = "已取消管理员授权"
                        showFeedback("已取消管理员授权", kind: .info)
                        return
                    }
                }

                let outcome = try await Task.detached(priority: .userInitiated) { () throws -> (ActivationResult, [NodeSummary], GeneralStateSnapshot) in
                    if !enabled && wasTunnel { _ = try? workflow.stopTunnel() }
                    sup.stop()
                    _ = try sup.start(externalController: enabled ? helper : nil)
                    let result = try workflow.activate(profileID: id, ruleDocument: document)
                    let nodes = try workflow.selectableNodes()
                    if enabled { _ = try workflow.startTunnel() }
                    let general = try workflow.general()
                    return (result, nodes, general)
                }.value

                tunnelServiceStatus = controller.statusText
                nodes = outcome.1
                defaultNode = outcome.0.defaultNode
                activeMixedPort = outcome.2.mixedPort
                tunnelEnabled = enabled
                preferredTunnel = enabled
                isTunnelBusy = false
                suppressPhaseReactions = false
                showFeedback(enabled ? "虚拟网卡已开启" : "虚拟网卡已关闭", kind: .success)
            } catch {
                // Recover cleanly: if System Proxy was active, restore non-privileged core; otherwise stop cleanly.
                if keepSystemProxy {
                    do {
                        let recovered = try await Task.detached(priority: .userInitiated) { () throws -> (ActivationResult, [NodeSummary], GeneralStateSnapshot) in
                            sup.stop()
                            _ = try sup.start()
                            let result = try workflow.activate(profileID: id, ruleDocument: document)
                            let nodes = try workflow.selectableNodes()
                            let general = try workflow.general()
                            return (result, nodes, general)
                        }.value
                        tunnelEnabled = false
                        nodes = recovered.1
                        defaultNode = recovered.0.defaultNode
                        activeMixedPort = recovered.2.mixedPort
                        showFeedback("虚拟网卡开启失败，已保持系统代理连接：\(error.localizedDescription)", kind: .error)
                    } catch {
                        await Task.detached(priority: .userInitiated) {
                            sup.stop()
                            _ = try? proxy.restoreLast()
                            settingsStore?.systemProxyEnabled = false
                        }.value
                        tunnelEnabled = false
                        systemProxyEnabled = false
                        activeMixedPort = nil
                        showFeedback("虚拟网卡开启失败：\(error.localizedDescription)", kind: .error)
                    }
                } else {
                    await Task.detached(priority: .userInitiated) { sup.stop() }.value
                    tunnelEnabled = false
                    activeMixedPort = nil
                    showFeedback("虚拟网卡开启失败：\(error.localizedDescription)", kind: .error)
                }
                tunnelServiceStatus = controller.statusText
                isTunnelBusy = false
                suppressPhaseReactions = false
            }
        }
    }

    func forceRestoreSystemProxy() {
        guard !isSystemProxyBusy else { return }
        isSystemProxyBusy = true
        let proxy = systemProxy
        let settingsStore = settings
        Task {
            do {
                let usedSnapshot = try await Task.detached(priority: .userInitiated) { () throws -> Bool in
                    if try proxy.restoreLast() {
                        settingsStore?.systemProxyEnabled = false
                        return true
                    } else {
                        try proxy.disableAll()
                        settingsStore?.systemProxyEnabled = false
                        return false
                    }
                }.value
                systemProxyEnabled = false
                showFeedback(usedSnapshot ? "已按快照恢复系统代理" : "已清除系统代理设置", kind: .success)
            } catch {
                showFeedback("恢复失败：\(error.localizedDescription)", kind: .error)
            }
            isSystemProxyBusy = false
        }
    }

    // MARK: - Subscription Actions (URL-only)

    func importProfileURL(_ urlString: String, name: String? = nil) {
        guard let workflow, !isProfileBusy else { return }
        isProfileBusy = true
        let wasCapturing = isMasterOn
        let document = ruleWorkbench?.loadDocument() ?? ruleDocument
        let sup = supervisor

        Task {
            do {
                let rec = try await workflow.importURL(urlString: urlString, name: name)
                let outcome = try await Task.detached(priority: .userInitiated) { () throws -> (ActivationResult, [NodeSummary], [ProfileRecord], Int?) in
                    try workflow.select(id: rec.id)
                    let shouldTempStop = !wasCapturing && sup.phase == .idle
                    if sup.phase != .connected(try CoreHelloSummary(dictionary: ["protocol": 1])) && !wasCapturing {
                        if case .connected = sup.phase {} else { _ = try sup.start() }
                    }
                    let result = try workflow.activate(profileID: rec.id, ruleDocument: document)
                    let nodes = try workflow.selectableNodes()
                    let port = (try? workflow.general())?.mixedPort
                    if shouldTempStop { sup.stop() }
                    let all = try workflow.allProfiles()
                    return (result, nodes, all, port)
                }.value

                profiles = outcome.2
                selectedProfileID = rec.id
                defaultNode = outcome.0.defaultNode
                nodes = outcome.1
                if wasCapturing { activeMixedPort = outcome.3 ?? activeMixedPort }
                delayValues = [:]
                if let notice = pinnedFallbackNotice(for: outcome.0) {
                    showFeedback("已导入「\(rec.name)」（\(outcome.0.nodeCount) 个节点）；\(notice)", kind: .warning)
                } else {
                    showFeedback("已导入「\(rec.name)」（\(outcome.0.nodeCount) 个节点）", kind: .success)
                }
            } catch {
                refreshFromStore()
                showFeedback("导入失败：\(error.localizedDescription)", kind: .error)
            }
            isProfileBusy = false
        }
    }

    func selectProfile(_ id: String) {
        guard let workflow, !isProfileBusy, id != selectedProfileID else { return }
        isProfileBusy = true
        let wasConnected = isConnected
        let document = ruleDocument
        let sup = supervisor

        Task {
            do {
                let outcome = try await Task.detached(priority: .userInitiated) { () throws -> (ActivationResult, [NodeSummary], [ProfileRecord], GeneralStateSnapshot) in
                    try workflow.select(id: id)
                    if !wasConnected { _ = try sup.start() }
                    let result = try workflow.activate(profileID: id, ruleDocument: document)
                    let general = try workflow.general()
                    let nodes = try workflow.selectableNodes()
                    if !wasConnected { sup.stop() }
                    let all = try workflow.allProfiles()
                    return (result, nodes, all, general)
                }.value

                selectedProfileID = id
                defaultNode = outcome.0.defaultNode
                nodes = outcome.1
                profiles = outcome.2
                mode = outcome.3.mode
                if wasConnected { activeMixedPort = outcome.3.mixedPort }
                delayValues = [:]
                if let notice = pinnedFallbackNotice(for: outcome.0) {
                    showFeedback("已切换订阅（\(outcome.0.nodeCount) 个节点）；\(notice)", kind: .warning)
                } else {
                    showFeedback("已切换订阅（\(outcome.0.nodeCount) 个节点）", kind: .success)
                }
            } catch {
                refreshFromStore()
                showFeedback("切换失败：\(error.localizedDescription)", kind: .error)
            }
            isProfileBusy = false
        }
    }

    func refreshActiveProfile() {
        guard let id = selectedProfileID else { return }
        refreshProfile(id)
    }

    func refreshProfile(_ id: String) {
        guard let workflow, profileActionID == nil else { return }
        let document = ruleWorkbench?.loadDocument() ?? ruleDocument
        let isCurrentlySelected = (id == selectedProfileID)
        let wasConnected = isConnected
        let sup = supervisor
        profileActionID = id

        Task {
            do {
                let record = try await workflow.refreshProfile(id: id)
                var fallbackNotice: String?
                if isCurrentlySelected {
                    let activation = try await Task.detached(priority: .userInitiated) { () throws -> (ActivationResult, [NodeSummary], Int?) in
                        if !wasConnected { _ = try sup.start() }
                        let result = try workflow.activate(profileID: id, ruleDocument: document)
                        let nodes = try workflow.selectableNodes()
                        let port = (try? workflow.general())?.mixedPort
                        if !wasConnected { sup.stop() }
                        return (result, nodes, port)
                    }.value
                    nodes = activation.1
                    defaultNode = activation.0.defaultNode
                    if wasConnected, let p = activation.2 { activeMixedPort = p }
                    fallbackNotice = pinnedFallbackNotice(for: activation.0)
                }
                profiles = (try? workflow.allProfiles()) ?? profiles
                if let notice = fallbackNotice {
                    showFeedback("订阅「\(record.name)」已更新；\(notice)", kind: .warning)
                } else {
                    showFeedback("订阅「\(record.name)」已更新", kind: .success)
                }
            } catch {
                profiles = (try? workflow.allProfiles()) ?? profiles
                showFeedback("更新失败：\(error.localizedDescription)", kind: .error)
            }
            profileActionID = nil
        }
    }

    func renameProfile(_ id: String, to name: String) {
        guard let workflow else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isProfileBusy = true
        Task {
            do {
                let updated = try await Task.detached(priority: .userInitiated) { () throws -> [ProfileRecord] in
                    try workflow.rename(id: id, name: trimmed)
                    return try workflow.allProfiles()
                }.value
                profiles = updated
                showFeedback("已重命名为「\(trimmed)」", kind: .success)
            } catch {
                showFeedback("重命名失败：\(error.localizedDescription)", kind: .error)
            }
            isProfileBusy = false
        }
    }

    func deleteProfile(_ id: String) {
        guard let workflow, !isProfileBusy else { return }
        let wasSelected = (selectedProfileID == id)
        isProfileBusy = true

        Task {
            if wasSelected && isConnected {
                await disconnectAsync()
            }
            do {
                let updated = try await Task.detached(priority: .userInitiated) { () throws -> [ProfileRecord] in
                    try workflow.delete(id: id)
                    let remaining = try workflow.allProfiles()
                    if wasSelected {
                        try workflow.database.selectProfile(id: remaining.first?.id)
                    }
                    return try workflow.allProfiles()
                }.value

                profiles = updated
                if wasSelected {
                    selectedProfileID = updated.first?.id
                    defaultNode = updated.first?.defaultNode
                    nodes = []
                    delayValues = [:]
                    if let nextID = selectedProfileID {
                        await preloadNodesIfNeeded(profileID: nextID)
                    }
                }
                showFeedback("订阅已删除", kind: .info)
            } catch {
                showFeedback("删除失败：\(error.localizedDescription)", kind: .error)
            }
            isProfileBusy = false
        }
    }

    // MARK: - Mode, Node Selection & Latency

    func changeMode(_ newMode: TunnelMode) {
        guard let workflow, newMode != mode else { return }
        mode = newMode
        settings?.mode = newMode.rawValue
        guard isConnected else { return }
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    _ = try workflow.setMode(newMode)
                }.value
            } catch {
                showFeedback("切换模式失败：\(error.localizedDescription)", kind: .error)
            }
        }
    }

    func changeDefaultNode(_ name: String) {
        guard let workflow, !isNodeSwitching, name != defaultNode else { return }
        isNodeSwitching = true
        let liveCore = isConnected
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    if liveCore {
                        try workflow.setDefaultNode(name)
                    } else if var record = try workflow.database.selectedProfile() {
                        record.defaultNode = name
                        record.globalNode = name
                        record.updatedAt = Date()
                        try workflow.database.saveProfile(record)
                    }
                }.value
                defaultNode = name
            } catch {
                showFeedback("切换节点失败：\(error.localizedDescription)", kind: .error)
            }
            isNodeSwitching = false
        }
    }

    func testAllDelays() {
        guard let workflow, !isTestingAll else { return }
        let names = nodes.map(\.name)
        guard !names.isEmpty else { return }
        guard let profileID = selectedProfileID else { return }

        let cancelFlag = AtomicCancelFlag()
        delayCancelFlag = cancelFlag
        isTestingAll = true
        delayProgressCompleted = 0
        delayProgressTotal = names.count

        let wasConnected = isConnected
        let sup = supervisor
        let document = ruleDocument
        let onOutcome: @Sendable (DelayOutcome) -> Void = { [weak self] outcome in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.delayValues[outcome.name] = outcome.value
                self.delayProgressCompleted += 1
            }
        }

        Task.detached(priority: .userInitiated) { [weak self] in
            var startedTemporarily = false
            if !wasConnected {
                do {
                    _ = try sup.start()
                    _ = try workflow.activate(profileID: profileID, ruleDocument: document)
                    startedTemporarily = true
                } catch {
                    await MainActor.run { [weak self] in
                        self?.isTestingAll = false
                        self?.delayCancelFlag = nil
                        self?.showFeedback("测速启动失败：\(error.localizedDescription)", kind: .error)
                    }
                    return
                }
            }

            _ = workflow.testAllDelays(
                nodes: names,
                timeoutMs: 2500,
                maxConcurrency: 6,
                isCancelled: { cancelFlag.isCancelled },
                onProgress: onOutcome
            )

            if startedTemporarily {
                let stillDisconnected = await MainActor.run { [weak self] in !(self?.isMasterOn ?? false) }
                if stillDisconnected { sup.stop() }
            }

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isTestingAll = false
                self.delayCancelFlag = nil
                if cancelFlag.isCancelled {
                    self.showFeedback("已停止测速", kind: .info)
                } else {
                    let okCount = names.filter { (self.delayValues[$0] ?? -1) > 0 }.count
                    self.showFeedback("测速完成：\(okCount)/\(names.count) 个可用", kind: .success)
                }
            }
        }
    }

    func cancelDelayTests() {
        delayCancelFlag?.cancel()
    }

    // MARK: - Plain-Text Rules & JS Script

    private func pinnedFallbackNotice(for result: ActivationResult) -> String? {
        guard !result.fallbackPinnedNodes.isEmpty else { return nil }
        let list = result.fallbackPinnedNodes.prefix(3).joined(separator: "、")
        let suffix = result.fallbackPinnedNodes.count > 3 ? " 等 \(result.fallbackPinnedNodes.count) 个节点" : ""
        return "自定义规则中指定的「\(list)」\(suffix)不存在，已自动改走当前节点「\(result.defaultNode)」"
    }

    func prepareRuleDraft() {
        if !hasUnsavedRuleChanges {
            ruleDraft = ruleDocument
            ruleValidationIssues = []
        }
    }

    func updateRulesText(_ text: String) {
        if ruleDraft.rulesText != text {
            ruleDraft.rulesText = text
            if !ruleValidationIssues.isEmpty { ruleValidationIssues = [] }
        }
    }

    func updateScriptSource(_ text: String) {
        if ruleDraft.scriptSource != text {
            ruleDraft.scriptSource = text
            if !ruleValidationIssues.isEmpty { ruleValidationIssues = [] }
        }
    }

    func setUseUpstreamRules(_ enabled: Bool) {
        if ruleDraft.useUpstreamRules != enabled {
            ruleDraft.useUpstreamRules = enabled
            if !ruleValidationIssues.isEmpty { ruleValidationIssues = [] }
        }
    }

    func resetRuleDraft() {
        ruleDraft = ruleDocument
        ruleValidationIssues = []
        showFeedback("已放弃未应用的更改", kind: .info)
    }

    func applyRuleDocument() {
        guard let workflow, let workbench = ruleWorkbench, !isRuleApplying else { return }

        let candidate = ruleDraft
        let previous = ruleDocument
        let knownNodes = nodes.map(\.name)
        let issues = workbench.validate(candidate, nodeNames: knownNodes)
        guard issues.isEmpty else {
            ruleValidationIssues = issues
            showFeedback("校验发现 \(issues.count) 处错误，请修正后再应用", kind: .error)
            return
        }

        ruleValidationIssues = []
        isRuleApplying = true
        let liveProfileID = selectedProfileID
        let liveConnected = isConnected

        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    if liveConnected, let id = liveProfileID {
                        _ = try workflow.activateAtomically(
                            profileID: id,
                            ruleDocument: candidate,
                            rollbackDocument: previous
                        )
                    }
                    try workbench.saveDocument(candidate)
                }.value

                ruleDocument = candidate
                ruleDraft = candidate
                let count = RuleWorkbench.activeRuleCount(candidate.rulesText)
                let upstreamSuffix = (candidate.useUpstreamRules && upstreamRuleCount > 0)
                    ? " + \(String(upstreamRuleCount)) 条订阅规则"
                    : ""
                showFeedback(
                    liveConnected
                        ? "已生效（\(count) 条自定义规则\(upstreamSuffix)）"
                        : "已保存（\(count) 条自定义规则\(upstreamSuffix)，连接时生效）",
                    kind: .success
                )
            } catch {
                if case RuleWorkbenchError.rollbackFailed(let message) = error {
                    showFeedback(message, kind: .error)
                } else {
                    showFeedback("应用失败，已回滚上一版：\(error.localizedDescription)", kind: .error)
                }
            }
            isRuleApplying = false
        }
    }

    // MARK: - TUN Helper Installation (Settings)

    func refreshTunnelStatus() {
        let controller = tunnelServiceController
        Task {
            let statusText = await Task.detached(priority: .utility) { controller.statusText }.value
            tunnelServiceStatus = statusText
        }
    }

    func installTunnelHelper() {
        let controller = tunnelServiceController
        let helper = tunnelHelperClient
        let forceReinstall = isTunnelServiceInstalled
        Task {
            do {
                let (readiness, text) = try await Task.detached(priority: .userInitiated) { () throws -> (TunnelHelperReadiness, String) in
                    let readiness = try controller.ensureReady(client: helper, forceReinstall: forceReinstall)
                    return (readiness, controller.statusText)
                }.value
                tunnelServiceStatus = text
                switch readiness {
                case .userCanceled:
                    tunnelMessage = "已取消管理员授权"
                    showFeedback("已取消管理员授权", kind: .info)
                case .ready(let reinstalled):
                    tunnelMessage = reinstalled ? "虚拟网卡后台服务已安装并就绪" : "后台服务状态：\(tunnelStatusTitle)"
                    showFeedback(reinstalled ? "后台服务已安装并就绪" : "后台服务已就绪", kind: .success)
                }
            } catch {
                tunnelServiceStatus = controller.statusText
                tunnelMessage = "安装失败：\(error.localizedDescription)"
                showFeedback("安装后台服务失败：\(error.localizedDescription)", kind: .error)
            }
        }
    }

    func uninstallTunnelHelper() {
        guard !tunnelEnabled else {
            showFeedback("请先关闭虚拟网卡再卸载服务", kind: .warning)
            return
        }
        let controller = tunnelServiceController
        let helper = tunnelHelperClient
        Task {
            do {
                let text = try await Task.detached(priority: .userInitiated) { () throws -> String in
                    helper.disconnect()
                    try controller.uninstall()
                    return controller.statusText
                }.value
                tunnelServiceStatus = text
                tunnelMessage = "已卸载后台服务"
                showFeedback("后台服务已卸载", kind: .info)
            } catch TunnelServiceError.userCanceled {
                tunnelServiceStatus = controller.statusText
                tunnelMessage = "已取消管理员授权"
                showFeedback("已取消管理员授权", kind: .info)
            } catch {
                tunnelServiceStatus = controller.statusText
                tunnelMessage = "卸载失败：\(error.localizedDescription)"
                showFeedback("卸载后台服务失败：\(error.localizedDescription)", kind: .error)
            }
        }
    }

    func pingTunnelHelper() {
        let client = tunnelHelperClient
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                client.connect()
                return client.ping(timeout: 3)
            }.value
            switch result {
            case .success(let text):
                tunnelMessage = "正常：\(text)"
                showFeedback("后台服务通信正常", kind: .success)
            case .failure(let error):
                tunnelMessage = "失败：\(error.localizedDescription)"
                showFeedback("后台通信失败：\(error.localizedDescription)", kind: .error)
            }
        }
    }

    static func modeName(for mode: TunnelMode) -> String {
        switch mode {
        case .rule: return "规则"
        case .global: return "全局"
        case .direct: return "直连"
        }
    }
}
