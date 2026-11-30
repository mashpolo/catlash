import SwiftUI

struct UnsavedChangesBackButton: ViewModifier {
    let hasUnsavedChanges: Bool
    let saving: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingDiscard = false

    init(hasUnsavedChanges: Bool, saving: Bool = false) {
        self.hasUnsavedChanges = hasUnsavedChanges
        self.saving = saving
    }

    func body(content: Content) -> some View {
        content
            .navigationBarBackButtonHidden(hasUnsavedChanges || saving)
            .interactiveDismissDisabled(hasUnsavedChanges || saving)
            .toolbar {
                if hasUnsavedChanges || saving {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("返回", systemImage: "chevron.left") { confirmingDiscard = true }
                            .disabled(saving)
                            .alert("放弃未保存的修改？", isPresented: $confirmingDiscard) {
                                Button("放弃修改", role: .destructive) { dismiss() }
                                Button("继续编辑", role: .cancel) {}
                            }
                    }
                }
            }
    }
}

struct OnDemandSettingsView: View {
    @ObservedObject var model: ProbeModel
    @State private var savingPolicy: OnDemandPolicy?
    @State private var editing: OnDemandRule?
    @State private var editMode = EditMode.inactive
    @State private var loaded = false

    private var policy: OnDemandPolicy { savingPolicy ?? model.onDemandPolicy }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { policy.enabled }, set: { enabled in
                    update { $0.enabled = enabled }
                })) {
                    ClientRow(title: "启用按需连接", symbol: "bolt.horizontal.circle.fill", color: .cyan)
                }
                LabeledContent("系统状态", value: systemStatus)
                if savingPolicy != nil {
                    ProgressView("正在保存…")
                } else if !model.onDemandMessage.isEmpty {
                    Text(model.onDemandMessage).font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("ondemand-result")
                }
            }
            Section("网络规则") {
                if policy.rules.isEmpty { Text("尚无规则").foregroundStyle(.secondary) }
                ForEach(policy.rules) { rule in
                    Button { editing = rule } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(rule.name).foregroundStyle(.primary)
                            Text(ruleDescription(rule)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { offsets in update { $0.rules.remove(atOffsets: offsets) } }
                .onMove { offsets, destination in update { $0.rules.move(fromOffsets: offsets, toOffset: destination) } }
                Button { editing = OnDemandRule(name: "", network: .wifi, action: .disconnect) } label: {
                    Label("添加网络规则", systemImage: "plus")
                }.accessibilityIdentifier("ondemand-rule")
            }
            Section {
                Button("重新读取") { Task { await model.loadOnDemandPolicy() } }
                ClientLearnMoreDisclosure {
                    Text("启用前请先准备配置。系统按顺序匹配规则，第一条匹配的规则决定是否连接 VPN。Wi-Fi 名称留空时匹配所有 Wi-Fi，未匹配时保持当前状态。")
                    Text("启用按需连接后，手动断开时系统可能再次连接。关闭上方开关即可停止自动连接。")
                }
            }
        }
        .clientTabBarClearance()
        .disabled(!loaded || savingPolicy != nil || model.onDemandBusy || model.isStarting || model.isConnecting)
        .environment(\.editMode, $editMode)
        .navigationTitle("按需连接").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(editMode.isEditing ? "完成" : "编辑") {
                    withAnimation { editMode = editMode.isEditing ? .inactive : .active }
                }.disabled((!editMode.isEditing && policy.rules.isEmpty) || savingPolicy != nil || model.onDemandBusy)
            }
        }
        .task {
            guard !loaded else { return }
            await model.loadOnDemandPolicy()
            loaded = true
        }
        .sheet(item: $editing) { rule in
            NavigationStack {
                OnDemandRuleView(rule: rule) { value in
                    update { policy in
                        if let index = policy.rules.firstIndex(where: { $0.id == value.id }) { policy.rules[index] = value }
                        else { policy.rules.append(value) }
                    }
                }
            }
        }
    }

    private func update(_ change: (inout OnDemandPolicy) -> Void) {
        var updated = policy
        change(&updated)
        guard updated != policy else { return }
        savingPolicy = updated
        Task {
            _ = await model.saveOnDemandPolicy(updated)
            savingPolicy = nil
        }
    }

    private var systemStatus: String {
        guard ProbeModel.supportsVPN else { return "模拟器：未启用" }
        guard let enabled = model.onDemandSystemEnabled else { return "未确认，请重新读取" }
        return enabled ? "已启用" : "未启用"
    }

    private func ruleDescription(_ rule: OnDemandRule) -> String {
        let network = rule.network == .wifi ? (rule.ssid.isEmpty ? "所有 Wi-Fi" : "Wi-Fi · " + rule.ssid) : rule.network == .cellular ? "蜂窝网络" : "任意网络"
        let action = rule.action == .connect ? "连接 VPN" : rule.action == .disconnect ? "断开 VPN" : "保持当前状态"
        return network + " → " + action
    }
}

private struct OnDemandRuleView: View {
    @Environment(\.dismiss) private var dismiss
    @State var rule: OnDemandRule
    let save: (OnDemandRule) -> Void
    @State private var message = ""

    var body: some View {
        Form {
            Section {
                TextField("规则名称", text: $rule.name)
                    .accessibilityIdentifier("ondemand-rule-name")
                Picker("网络类型", selection: $rule.network) {
                    Text("Wi-Fi").tag(OnDemandRule.Network.wifi)
                    Text("蜂窝网络").tag(OnDemandRule.Network.cellular)
                    Text("任意网络").tag(OnDemandRule.Network.any)
                }
                if rule.network == .wifi {
                    TextField("SSID（留空匹配所有 Wi-Fi）", text: $rule.ssid)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
            }
            Section("匹配后行为") {
                Picker("匹配后行为", selection: $rule.action) {
                    Text("断开 VPN").tag(OnDemandRule.Action.disconnect)
                    Text("连接 VPN").tag(OnDemandRule.Action.connect)
                    Text("保持当前状态").tag(OnDemandRule.Action.ignore)
                }.pickerStyle(.inline).labelsHidden()
            }
            if !message.isEmpty { Section { Text(message).foregroundStyle(.red) } }
            Section { Text("点「完成」后自动保存规则。").font(.footnote).foregroundStyle(.secondary) }
        }
        .navigationTitle("网络规则").navigationBarTitleDisplayMode(.inline)
        .onChange(of: rule.network) { _, network in if network != .wifi { rule.ssid = "" } }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") {
                    do {
                        try OnDemandPolicy(rules: [rule]).validate()
                        save(rule)
                        dismiss()
                    } catch { message = error.localizedDescription }
                }
            }
        }
    }
}

struct VPNSettingsView: View {
    @ObservedObject var model: ProbeModel
    @ObservedObject var library: LibraryModel
    @State private var configuration: TunnelSettingsSummary?
    @State private var configurationMessage = ""
    @State private var loadGeneration: UInt64 = 0

    var body: some View {
        Form {
            Section("连接状态") {
                ClientRow(title: "VPN", symbol: "shield.lefthalf.filled", detail: model.statusText)
                LabeledContent("连接方式", value: model.onDemandSystemEnabled == true ? "系统按需连接" : "手动")
            }
            Section("当前连接") {
                if let configuration {
                    ClientRow(title: "路由策略", symbol: "arrow.triangle.branch", detail: usesYAML ? "YAML 默认路由" : "仅 1.1.1.1")
                    ClientRow(title: "DNS", symbol: "network", detail: usesYAML ? "按当前配置与 DNS 覆盖项生成" : "使用系统 DNS", color: .cyan)
                    ClientRow(title: "IPv6", symbol: "globe", detail: usesYAML ? "由 YAML 决定" : "未启用", color: .purple)
                    LabeledContent("MTU", value: String(configuration.mtu))
                } else {
                    Text(configurationMessage.isEmpty ? "连接后显示实际隧道设置" : configurationMessage).foregroundStyle(.secondary)
                }
            }
            Section {
                NavigationLink("DNS 与 TUN 覆盖") { DNSOverrideSettingsView(library: library) }
                    .accessibilityIdentifier("vpn-dns-overrides")
            } footer: {
                Text("已连接时，保存覆盖项会自动重连并生效。未连接时，在下次连接时生效。")
            }
            Section {
                NavigationLink("基础连接诊断") { ConnectionView(model: model) }
                    .accessibilityIdentifier("vpn-diagnostics")
            }
        }
        .clientTabBarClearance()
        .navigationTitle("VPN").navigationBarTitleDisplayMode(.inline)
        .task(id: model.activeRuntimeRevision) { await loadConfiguration() }
    }

    private var usesYAML: Bool {
        configuration?.usesYAML == true
    }

    private func loadConfiguration() async {
        guard !Task.isCancelled else { return }
        loadGeneration &+= 1
        let generation = loadGeneration
        configuration = nil
        configurationMessage = ""
        guard let revision = model.activeRuntimeRevision else { return }
        configurationMessage = "正在读取连接设置…"
        do {
            let root = try model.snapshotDirectory()
            let configuration = try await Task.detached(priority: .utility) {
                let configuration = try RuntimeConfiguration.decode(SnapshotStore(root: root).load(revision: revision))
                return TunnelSettingsSummary(configuration: configuration)
            }.value
            guard generation == loadGeneration, !Task.isCancelled, model.activeRuntimeRevision == revision else { return }
            self.configuration = configuration
            configurationMessage = ""
        } catch {
            guard generation == loadGeneration, !Task.isCancelled, model.activeRuntimeRevision == revision else { return }
            configuration = nil
            configurationMessage = "无法读取连接设置：\(error.localizedDescription)"
        }
    }
}

private struct TunnelSettingsSummary: Sendable {
    let mtu: Int
    let usesYAML: Bool

    init(configuration: RuntimeConfiguration) {
        mtu = configuration.mtu
        if case .mihomo = configuration.outbound { usesYAML = true }
        else { usesYAML = false }
    }
}
