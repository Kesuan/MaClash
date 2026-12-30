import SwiftUI
import AppCore

enum PreferencesTab: String, CaseIterable, Identifiable {
    case rules
    case settings

    var id: Self { self }

    var title: String {
        switch self {
        case .rules: return "规则"
        case .settings: return "设置"
        }
    }

    static var initial: PreferencesTab {
        let raw = ProcessInfo.processInfo.environment["MACLASH_INITIAL_PREF_TAB"] ?? ""
        return PreferencesTab(rawValue: raw) ?? .rules
    }
}

struct PreferencesView: View {
    @ObservedObject var model: AppModel
    @State private var tab: PreferencesTab = PreferencesTab.initial

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Picker("面板", selection: $tab) {
                    ForEach(PreferencesTab.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 200)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)

            Divider()

            if let feedback = model.feedback {
                CompactFeedbackBar(item: feedback) { model.dismissFeedback() }
            }

            switch tab {
            case .rules:
                PlainRulesEditorView(model: model)
            case .settings:
                MinimalSettingsView(model: model)
            }
        }
        .frame(minWidth: 540, minHeight: 460)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

// MARK: - Plain-Text Rules + Optional JS Script

private struct PlainRulesEditorView: View {
    @ObservedObject var model: AppModel
    @State private var editorTab: EditorSubTab = EditorSubTab.initial

    private enum EditorSubTab: String, Identifiable {
        case rules
        case script

        var id: Self { self }

        static var initial: EditorSubTab {
            let raw = ProcessInfo.processInfo.environment["MACLASH_INITIAL_RULE_TAB"] ?? ""
            return EditorSubTab(rawValue: raw) ?? .rules
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("编辑项", selection: $editorTab) {
                    Text("自定义规则 (\(RuleWorkbench.activeRuleCount(model.ruleDraft.rulesText)))")
                        .tag(EditorSubTab.rules)
                    Text(model.ruleDraft.scriptSource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "JS 脚本" : "JS 脚本 · 已写")
                        .tag(EditorSubTab.script)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                Spacer()

                if editorTab == .rules {
                    Menu("插入") {
                        Button("示例规则") {
                            let sample = """
                            # 省略目标或写 PROXY：自动跟随当前选中节点
                            DOMAIN-SUFFIX,opencode.ai
                            PROCESS-NAME-REGEX,(?i)opencode,PROXY
                            # 也可显式指定直连、拦截或固定节点
                            DOMAIN-SUFFIX,internal.local,DIRECT
                            DOMAIN-KEYWORD,ads,REJECT
                            """
                            let current = model.ruleDraft.rulesText.trimmingCharacters(in: .whitespacesAndNewlines)
                            model.updateRulesText(current.isEmpty ? sample : current + "\n" + sample)
                        }
                        if !model.nodes.isEmpty {
                            Menu("插入指定节点规则行") {
                                ForEach(model.nodes.prefix(25), id: \.name) { node in
                                    Button(node.name) {
                                        let line = "DOMAIN-SUFFIX,example.com,\(node.name)"
                                        let current = model.ruleDraft.rulesText.trimmingCharacters(in: .whitespacesAndNewlines)
                                        model.updateRulesText(current.isEmpty ? line : current + "\n" + line)
                                    }
                                }
                            }
                        }
                    }
                    .controlSize(.small)
                } else {
                    Button("插入模板") {
                        model.updateScriptSource("""
                        function main(config) {
                          config["log-level"] = "warning";
                          return config;
                        }
                        """)
                    }
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            if let validation = model.ruleValidationMessage {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.caption)
                        .padding(.top, 2)
                    Text(validation)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.red.opacity(0.08))
            }

            VStack(alignment: .leading, spacing: 10) {
                if editorTab == .rules {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text("使用订阅自带规则")
                                    .font(.callout.weight(.medium))
                                if model.upstreamRuleCount > 0 {
                                    Text("\(String(model.upstreamRuleCount)) 条")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(Color.secondary.opacity(0.12), in: Capsule())
                                }
                            }
                            Text(upstreamRuleSubtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }

                        Spacer(minLength: 8)

                        Toggle("使用订阅自带规则", isOn: Binding(
                            get: { model.ruleDraft.useUpstreamRules },
                            set: { model.setUseUpstreamRules($0) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
                    }
                }

                Text(editorTab == .rules
                     ? "一行一条 Clash 规则（类型,匹配值[,目标]），省略目标或写 PROXY 默认走当前选中节点，也可显式指定节点 / DIRECT / REJECT。"
                     : "在配置合成前运行 JavaScript（main(config)）；留空表示不启用脚本。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                CodeTextView(text: Binding(
                    get: { editorTab == .rules ? model.ruleDraft.rulesText : model.ruleDraft.scriptSource },
                    set: { value in
                        if editorTab == .rules {
                            model.updateRulesText(value)
                        } else {
                            model.updateScriptSource(value)
                        }
                    }
                ))
                .id(editorTab)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                }

                if editorTab == .rules {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(rulePrioritySummary)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            HStack(spacing: 10) {
                Button("放弃更改") { model.resetRuleDraft() }
                    .disabled(!model.hasUnsavedRuleChanges || model.isRuleApplying)

                Text("校验通过后生效，失败自动回滚")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer()

                Button {
                    model.applyRuleDocument()
                } label: {
                    HStack(spacing: 6) {
                        if model.isRuleApplying {
                            ProgressView().controlSize(.small)
                        }
                        Text("校验并应用")
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("s", modifiers: .command)
                .disabled(model.isRuleApplying)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        }
        .onAppear { model.prepareRuleDraft() }
    }

    private var upstreamRuleSubtitle: String {
        if model.upstreamRuleCount == 0 {
            return "当前订阅未包含自带规则；未命中自定义规则的流量默认直连（DIRECT）。"
        }
        if model.ruleDraft.useUpstreamRules {
            return "保留直连/拦截，其余代理组折叠为当前选中节点，排在下方自定义规则之后，未命中默认直连。"
        }
        return "已关闭：仅生效下方自定义规则，未命中流量默认直连（DIRECT）。"
    }

    private var rulePrioritySummary: String {
        let fallback = "MATCH,DIRECT"
        if model.ruleDraft.useUpstreamRules && model.upstreamRuleCount > 0 {
            return "顺序：自定义规则 → 订阅规则(\(String(model.upstreamRuleCount))) → \(fallback)"
        }
        return "顺序：自定义规则 → \(fallback)"
    }
}

// MARK: - Minimal Settings

private struct MinimalSettingsView: View {
    @ObservedObject var model: AppModel
    @State private var showDiagnostics = false

    var body: some View {
        Form {
            Section("虚拟网卡（TUN）服务") {
                LabeledContent("后台服务状态") {
                    StatusPill(
                        text: model.isTunnelBusy ? "切换中…" : model.tunnelStatusTitle,
                        tint: model.tunnelEnabled
                            ? .accentColor
                            : (model.isTunnelServiceInstalled ? .green : .secondary)
                    )
                }

                Text("开启虚拟网卡需安装系统级后台服务（首次安装或版本更新时需管理员密码 / 触控 ID 授权）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    Button(model.tunnelServiceNeedsUpdate ? "更新后台服务" : (model.isTunnelServiceInstalled ? "重新安装服务" : "安装后台服务")) {
                        model.installTunnelHelper()
                    }
                    .disabled(model.tunnelEnabled)
                    if model.tunnelServiceStatus != TunnelServiceStatus.notInstalled.rawValue {
                        Button("卸载服务") { model.uninstallTunnelHelper() }
                            .disabled(model.tunnelEnabled)
                    }
                }
            }

            Section("恢复") {
                LabeledContent("系统代理异常恢复") {
                    Button("强制恢复系统代理") { model.forceRestoreSystemProxy() }
                        .disabled(model.isSystemProxyBusy)
                }

                LabeledContent("终端代理命令") {
                    Button("复制环境变量（:\(String(model.effectivePort))）") {
                        model.copyProxyShellCommand()
                    }
                }
            }

            Section("关于") {
                LabeledContent("版本", value: "0.1.1")
                LabeledContent("许可", value: "GPL-3.0")
                Link("GitHub 仓库", destination: URL(string: "https://github.com/Kesuan/MaClash")!)

                DisclosureGroup("内核诊断", isExpanded: $showDiagnostics) {
                    VStack(alignment: .leading, spacing: 6) {
                        if let summary = model.helloSummary {
                            Text("\(summary.serverImplementation) \(summary.serverVersion) · 协议 v\(summary.protocolVersion)")
                                .font(.caption.monospaced())
                        } else {
                            Text("核心当前处于待机状态")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Text(model.supervisor.configuration.corePath)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        HStack(spacing: 10) {
                            Button("测试后台连接") { model.pingTunnelHelper() }
                            Button("刷新授权状态") { model.refreshTunnelStatus() }
                        }
                        if let message = model.tunnelMessage {
                            Text(message)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.top, 4)
                }
            }
        }
        .formStyle(.grouped)
    }
}
