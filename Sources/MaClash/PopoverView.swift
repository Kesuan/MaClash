import SwiftUI
import AppCore

struct PopoverView: View {
    @ObservedObject var model: AppModel
    var onOpenPreferences: () -> Void
    var onQuit: () -> Void

    @State private var searchText = ""
    @State private var hoveredNode: String?
    @State private var showImportSheet = false
    @State private var importURL = ""
    @State private var importName = ""
    @State private var showRenameSheet = false
    @State private var renameText = ""
    @State private var showDeleteAlert = false
    @State private var showTUNConfirm = false
    @State private var copiedCommand = false

    private var filteredNodes: [NodeSummary] {
        guard !searchText.isEmpty else { return model.nodes }
        return model.nodes.filter {
            $0.name.localizedCaseInsensitiveContains(searchText)
                || $0.type.localizedCaseInsensitiveContains(searchText)
        }
    }

    private var trimmedInlineURL: String {
        importURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isInlineURLValid: Bool {
        guard let url = URL(string: trimmedInlineURL),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              url.host != nil else { return false }
        return true
    }

    var body: some View {
        VStack(spacing: 0) {
            headerSection
            Divider()

            if let feedback = model.feedback {
                CompactFeedbackBar(item: feedback) { model.dismissFeedback() }
            }

            if model.profiles.isEmpty {
                onboardingSection
            } else {
                controlsSection
                Divider()
                nodesSection
            }

            Divider()
            footerSection
        }
        .frame(width: 360, height: 520)
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(isPresented: $showImportSheet) {
            importSubscriptionSheet
        }
        .sheet(isPresented: $showRenameSheet) {
            renameSubscriptionSheet
        }
        .confirmationDialog(
            model.tunnelServiceNeedsUpdate ? "更新虚拟网卡服务？" : "安装虚拟网卡服务？",
            isPresented: $showTUNConfirm,
            titleVisibility: .visible
        ) {
            Button(model.tunnelServiceNeedsUpdate ? "更新并开启" : "安装并开启") { model.setTUNEnabled(true) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("虚拟网卡会接管本机全部流量。需要输入管理员密码（或触控 ID）安装系统后台服务，安装完成后即可随时开关。")
        }
        .alert("删除当前订阅？", isPresented: $showDeleteAlert) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                if let id = model.selectedProfileID { model.deleteProfile(id) }
            }
        } message: {
            Text("仅删除该订阅记录，不会删除你的自定义规则与脚本。")
        }
    }

    // MARK: - Header (Unified Master Switch + Status + Copy Proxy Command)

    private var headerSection: some View {
        HStack(spacing: 10) {
            ConnectionStatusDot(phase: model.displayPhase, size: 10)

            VStack(alignment: .leading, spacing: 2) {
                Text(model.statusTitle)
                    .font(.headline)
                    .lineLimit(1)
                Text(model.statusSubtitle)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Button {
                model.copyProxyShellCommand()
                copiedCommand = true
                Task {
                    try? await Task.sleep(for: .seconds(1.4))
                    copiedCommand = false
                }
            } label: {
                Image(systemName: copiedCommand ? "checkmark" : "terminal")
                    .font(.callout)
                    .foregroundStyle(copiedCommand ? .green : .secondary)
                    .frame(width: 26, height: 26)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
                    }
            }
            .buttonStyle(.plain)
            .help("复制终端代理命令（127.0.0.1:\(String(model.effectivePort))）")

            Toggle("总开关", isOn: Binding(
                get: { model.isMasterOn },
                set: { model.setMasterEnabled($0) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.regular)
            .disabled(model.profiles.isEmpty || model.isConnectionBusy || model.isTunnelBusy)
            .help(model.isMasterOn ? "关闭 MaClash（⌘K）" : "开启 MaClash（⌘K）")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background {
            if model.isMasterOn {
                Color.green.opacity(0.06)
            }
        }
    }

    // MARK: - Empty State (Inline URL Import)

    private var onboardingSection: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "link.badge.plus")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.secondary)

            VStack(spacing: 4) {
                Text("粘贴订阅链接开始使用")
                    .font(.headline)
                Text("MaClash 只读取节点列表，分流由你的规则决定。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            VStack(spacing: 8) {
                TextField("https://example.com/subscription", text: $importURL)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(submitInlineImport)

                Button(action: submitInlineImport) {
                    HStack(spacing: 6) {
                        if model.isProfileBusy {
                            ProgressView().controlSize(.small)
                        }
                        Text("导入订阅")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!isInlineURLValid || model.isProfileBusy)
            }
            .frame(maxWidth: 280)

            Spacer()
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Capture Chips & Routing Mode

    private var controlsSection: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                CaptureToggleChip(
                    title: "系统代理",
                    systemImage: "globe",
                    isOn: model.systemProxyEnabled,
                    isBusy: model.isSystemProxyBusy,
                    accent: .green,
                    badgeText: nil
                ) {
                    model.toggleSystemProxy()
                }

                CaptureToggleChip(
                    title: "虚拟网卡",
                    systemImage: "shield.lefthalf.filled",
                    isOn: model.tunnelEnabled,
                    isBusy: model.isTunnelBusy,
                    accent: .accentColor,
                    badgeText: model.isTunnelServiceInstalled ? nil : (model.tunnelServiceNeedsUpdate ? "需更新" : "需安装")
                ) {
                    if model.tunnelEnabled {
                        model.setTUNEnabled(false)
                    } else if model.isTunnelServiceInstalled {
                        model.setTUNEnabled(true)
                    } else {
                        showTUNConfirm = true
                    }
                }
            }

            Picker("模式", selection: Binding(
                get: { model.mode },
                set: { model.changeMode($0) }
            )) {
                Text("规则").tag(TunnelMode.rule)
                Text("全局").tag(TunnelMode.global)
                Text("直连").tag(TunnelMode.direct)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    // MARK: - Flat Nodes List

    private var nodesSection: some View {
        VStack(spacing: 0) {
            // Search + Concurrent Delay Test Bar
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("搜索 \(model.nodes.count) 个节点…", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.callout)
                    if !searchText.isEmpty {
                        Button { searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
                }

                if model.isTestingAll {
                    Button {
                        model.cancelDelayTests()
                    } label: {
                        HStack(spacing: 4) {
                            ProgressView().controlSize(.mini)
                            Text("\(model.delayProgressCompleted)/\(model.delayProgressTotal)")
                                .font(.caption.monospacedDigit())
                        }
                    }
                    .controlSize(.small)
                    .help("点击停止测速")
                } else {
                    Button {
                        model.testAllDelays()
                    } label: {
                        Label("测速", systemImage: "bolt.horizontal")
                            .font(.caption)
                    }
                    .controlSize(.small)
                    .disabled(model.nodes.isEmpty)
                    .help("并发测试全部节点延迟")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            if model.nodes.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    if model.isProfileBusy || model.isLoadingNodes || model.profileActionID != nil {
                        ProgressView().controlSize(.small)
                        Text("正在加载节点…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("暂无节点")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Button("更新订阅") { model.refreshActiveProfile() }
                            .controlSize(.small)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredNodes.isEmpty {
                VStack {
                    Spacer()
                    Text("没有匹配的节点")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(filteredNodes, id: \.name) { node in
                            nodeRow(node)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func nodeRow(_ node: NodeSummary) -> some View {
        let isActive = (node.name == model.defaultNode)
        let isHovered = (hoveredNode == node.name)

        return Button {
            model.changeDefaultNode(node.name)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                    .font(.caption)
                    .foregroundStyle(isActive ? Color.accentColor : Color.secondary.opacity(0.3))
                    .frame(width: 14)

                Text(node.name)
                    .font(.callout.weight(isActive ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                ProtocolBadge(type: node.type)

                LatencyBadge(value: model.delayValues[node.name])
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(
                        isActive
                            ? Color.accentColor.opacity(0.11)
                            : (isHovered ? Color.primary.opacity(0.05) : Color.clear)
                    )
            }
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(model.isNodeSwitching)
        .onHover { inside in
            hoveredNode = inside ? node.name : (hoveredNode == node.name ? nil : hoveredNode)
        }
    }

    // MARK: - Footer (Subscription Switcher + Preferences/Rules + Quit)

    private var footerSection: some View {
        HStack(spacing: 6) {
            Menu {
                if !model.profiles.isEmpty {
                    ForEach(model.profiles, id: \.id) { profile in
                        Button {
                            model.selectProfile(profile.id)
                        } label: {
                            HStack {
                                Text("\(profile.name)（\(profile.nodeCount)）")
                                if profile.id == model.selectedProfileID {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                    Divider()
                    Button("更新当前订阅") { model.refreshActiveProfile() }
                    Button("重命名当前订阅…") {
                        renameText = model.activeProfile?.name ?? ""
                        showRenameSheet = true
                    }
                    Button("删除当前订阅…", role: .destructive) { showDeleteAlert = true }
                    Divider()
                }
                Button("添加订阅链接…") {
                    importURL = ""
                    importName = ""
                    showImportSheet = true
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "tray.and.arrow.down")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(model.activeProfile?.name ?? "添加订阅")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            if model.selectedProfileID != nil {
                Button {
                    model.refreshActiveProfile()
                } label: {
                    if model.profileActionID != nil {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .disabled(model.profileActionID != nil)
                .help("更新当前订阅")
            }

            Spacer(minLength: 4)

            Button(action: onOpenPreferences) {
                HStack(spacing: 4) {
                    if model.hasUnsavedRuleChanges {
                        Circle().fill(Color.orange).frame(width: 6, height: 6)
                    }
                    Image(systemName: "slider.horizontal.3")
                        .font(.caption)
                    Text("规则与设置")
                        .font(.caption.weight(.medium))
                }
            }
            .buttonStyle(.borderless)

            Button(action: onQuit) {
                Image(systemName: "power")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("退出 MaClash（⌘Q）")
            .padding(.leading, 4)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.bar)
    }

    // MARK: - Compact Sheets

    private var importSubscriptionSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("添加订阅链接")
                .font(.headline)

            VStack(alignment: .leading, spacing: 8) {
                TextField("https://example.com/subscription", text: $importURL)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(submitSheetImport)

                if !trimmedInlineURL.isEmpty && !isInlineURLValid {
                    Text("请输入有效的 http:// 或 https:// 链接")
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                TextField("名称（可选）", text: $importName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(submitSheetImport)
            }

            HStack {
                Spacer()
                Button("取消") { showImportSheet = false }
                    .keyboardShortcut(.cancelAction)
                Button("导入", action: submitSheetImport)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isInlineURLValid || model.isProfileBusy)
            }
        }
        .padding(18)
        .frame(width: 320)
    }

    private var renameSubscriptionSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("重命名订阅")
                .font(.headline)
            TextField("名称", text: $renameText)
                .textFieldStyle(.roundedBorder)
                .onSubmit(commitRename)
            HStack {
                Spacer()
                Button("取消") { showRenameSheet = false }
                    .keyboardShortcut(.cancelAction)
                Button("保存", action: commitRename)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 300)
    }

    private func submitInlineImport() {
        guard isInlineURLValid, !model.isProfileBusy else { return }
        let url = trimmedInlineURL
        importURL = ""
        model.importProfileURL(url)
    }

    private func submitSheetImport() {
        guard isInlineURLValid, !model.isProfileBusy else { return }
        let url = trimmedInlineURL
        let name = importName.trimmingCharacters(in: .whitespacesAndNewlines)
        showImportSheet = false
        importURL = ""
        importName = ""
        model.importProfileURL(url, name: name.isEmpty ? nil : name)
    }

    private func commitRename() {
        let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let id = model.selectedProfileID, !trimmed.isEmpty else { return }
        showRenameSheet = false
        model.renameProfile(id, to: trimmed)
    }
}
