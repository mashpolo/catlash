import SwiftUI

struct ProfileDetailView: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var probe: ProbeModel
    let profile: ProfileRecord
    @Environment(\.dismiss) private var dismiss
    @State private var editing: ProfileRecord?
    @State private var renaming = false
    @State private var deleting: ProfileRecord?
    @State private var name = ""
    @State private var operationError: String?

    private var current: ProfileRecord { model.profiles.first(where: { $0.id == profile.id }) ?? profile }
    private var syncing: Bool { model.syncDirectory != nil && model.syncEnabled }
    private var deleteLabel: String { syncing ? "仅删除本地（保留同步目录文件）" : "删除配置" }

    private var deleteMessage: String {
        var message = syncing ? "同步目录中的配置文件会保留。" : "此操作将删除本机配置，无法恢复。"
        if probe.isConnected, probe.activeRuntimeProfileID == profile.id {
            message += model.profiles.count > 1 ? "删除后将自动切换到其他配置。" : "这是当前运行的最后一份配置，删除后将没有其他配置可供切换。"
        }
        return message
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    Image(systemName: current.sourceURL == nil ? "doc.text.fill" : "icloud.fill").font(.largeTitle).foregroundStyle(.blue)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(current.displayName).font(.title3.bold())
                        Text(model.selectedID == profile.id ? "已选择" : "本地配置").font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(.vertical, 8)
                LabeledContent("来源", value: current.sourceURL == nil ? "本地 YAML" : "订阅")
                if let overview = current.overview {
                    NavigationLink {
                        List(overview.proxyNames.indices, id: \.self) { index in
                            Text(NodeDisplay.name(overview.proxyNames[index])).lineLimit(1).truncationMode(.middle)
                        }.navigationTitle("节点")
                    } label: { LabeledContent("节点", value: "\(overview.proxyNames.count)") }
                    .disabled(overview.proxyNames.isEmpty)
                    NavigationLink {
                        ProfileGroupsView(groups: overview.proxyGroups)
                    } label: { LabeledContent("策略组", value: "\(overview.proxyGroups.count)") }
                    .disabled(overview.proxyGroups.isEmpty)
                } else {
                    LabeledContent("节点", value: "—")
                    LabeledContent("策略组", value: "—")
                }
                LabeledContent("上次更新", value: DisplayFormat.dateTime(current.updatedAt))
            }
            if current.validationStatus == .invalidYAML {
                Section {
                    Label("配置文件格式有误，请编辑后保存。", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                }
            }
            if let url = current.sourceURL {
                SubscriptionProfileSection(model: model, profile: current, url: url)
            }
            Section {
                Button("选择此配置", systemImage: "checkmark.circle") { Task { operationError = await model.select(profile.id) } }
                    .disabled(model.busy || model.selectedID == profile.id)
                Button("编辑 YAML", systemImage: "square.and.pencil") { editing = current }
                Button("重命名", systemImage: "pencil") { name = current.displayName; renaming = true }
                Button("复制配置", systemImage: "doc.on.doc") { Task { operationError = await model.duplicate(current) } }
                Button(deleteLabel, systemImage: "trash", role: .destructive) { deleting = current }
            }.disabled(model.busy)
            if let operationError {
                Section { Text(operationError).font(.footnote).foregroundStyle(.red).textSelection(.enabled) }
            }
        }
        .navigationTitle(current.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editing) { record in LibraryEditorView(model: model, profile: record) }
        .alert("重命名", isPresented: $renaming) {
            TextField("配置名称", text: $name)
            Button("取消", role: .cancel) { }
            Button("保存") { Task { operationError = await model.rename(current, name: name) } }
        }
        .confirmationDialog("删除“\(current.displayName)”？", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible, presenting: deleting) { record in
            Button(deleteLabel, role: .destructive) {
                Task {
                    operationError = await model.delete(record)
                    if operationError == nil { dismiss() }
                }
            }
        } message: { _ in Text(deleteMessage) }
    }
}

struct GroupSelectionLabel: View {
    let model: LibraryModel
    let group: LibraryNodeGroup
    let groups: [String: LibraryNodeGroup]
    let connected: Bool

    var body: some View {
        let leaf = group.selectedLeaf(in: groups)
        let current = group.selected.map(NodeDisplay.name) ?? group.kind.unselectedLabel
        let path = leaf.map { $0.name == group.selected ? current : "\(current) → \(NodeDisplay.name($0.name))" } ?? current
        HStack(spacing: 3) {
            Text(path).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            if let leaf, let delay = model.delayResult(leaf.name, groupURL: leaf.testURL, connected: connected) {
                Text("·").foregroundStyle(.secondary)
                Text(delay.displayText).foregroundStyle(delay.displayColor).fixedSize()
            }
        }.font(.caption)
    }
}

struct NodeDelaySummaryRow: View {
    let summary: NodeDelaySummary?

    var body: some View {
        if let summary {
            Text("\(DisplayFormat.dateTime(summary.finishedAt)) 测速完成 · 可用 \(summary.available) / \(summary.total)")
                .font(.subheadline.monospacedDigit())
        }
    }
}

struct StrategyGroupsView: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var probe: ProbeModel
    @State private var search = ""

    var body: some View {
        List {
            let groups = model.nodeGroups(connected: probe.isConnected)
            let groupsByName = groups.indexedByName
            ForEach(groups.filter { NodeDisplay.matches($0.name, search: search) }) { group in
                NavigationLink {
                    StrategyGroupDetailView(model: model, probe: probe, groupName: group.name)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "square.3.layers.3d").font(.title2).foregroundStyle(.blue)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(NodeDisplay.name(group.name)).font(.headline).lineLimit(1).truncationMode(.middle)
                            GroupSelectionLabel(model: model, group: group, groups: groupsByName, connected: probe.isConnected)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 5) {
                            Text("\(group.members.count) 个节点").font(.caption).foregroundStyle(.secondary)
                        }
                    }.padding(.vertical, 8)
                }
            }
            if groups.isEmpty {
                ContentUnavailableView("暂无策略组", systemImage: "square.3.layers.3d", description: Text("选择含策略组的配置后，返回查看。"))
            }
        }
        .navigationTitle("策略组")
        .searchable(text: $search, prompt: "搜索策略组")
    }
}

struct StrategyGroupDetailView: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var probe: ProbeModel
    let groupName: String
    @State private var search = ""
    @State private var detail: NodeDetailDestination?

    var body: some View {
        List {
            let groups = model.nodeGroups(connected: probe.isConnected)
            let groupsByName = groups.indexedByName
            NodeDelaySummaryRow(summary: model.delaySummary)
            if let group = groupsByName[groupName] {
                let candidates = group.members.filter { NodeDisplay.matches($0, search: search) }
                Section {
                    LabeledContent("选择方式", value: group.kind.label)
                    LabeledContent("当前节点") {
                        GroupSelectionLabel(model: model, group: group, groups: groupsByName, connected: probe.isConnected)
                    }
                }
                Section("节点") {
                    if model.isTestingDelays {
                        Button("取消测速", systemImage: "stop.circle") {
                            Task { await model.cancelDelay(using: probe) }
                        }
                    } else {
                        Button(search.isEmpty ? "整组测速" : "测速搜索结果", systemImage: "gauge.with.dots.needle.50percent") {
                            Task { await model.testDelays(candidates, groupURL: group.testURL, using: probe) }
                        }.disabled(!probe.isConnected || candidates.isEmpty)
                            .accessibilityIdentifier("test-group-\(group.name)")
                    }
                    ForEach(model.visibleNodes(candidates, groupURL: group.testURL, connected: probe.isConnected), id: \.self) { node in
                        StrategyNodeRow(model: model, probe: probe, group: group, memberGroup: groupsByName[node], node: node, detail: $detail)
                    }
                }
            } else { Text("策略组已变更，请返回刷新。").foregroundStyle(.secondary) }
        }.navigationTitle(NodeDisplay.name(groupName)).navigationBarTitleDisplayMode(.inline)
            .sheet(item: $detail) { destination in
                NavigationStack { NodeDetailView(model: model, probe: probe, groupName: destination.groupName, node: destination.node) }
            }
            .searchable(text: $search, prompt: "搜索节点")
            .toolbar { ProxyDelayDisplayMenu(model: model) }
    }
}

struct NodeDetailDestination: Hashable, Identifiable {
    let groupName: String
    let node: String
    var id: Self { self }
}

struct StrategyNodeRow: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var probe: ProbeModel
    let group: LibraryNodeGroup
    let memberGroup: LibraryNodeGroup?
    let node: String
    @Binding var detail: NodeDetailDestination?
    @AppStorage(NodeDisplaySettings.iconsKey) private var showIcons = false
    @AppStorage(NodeDisplaySettings.compactKey) private var compactRows = false

    private var selected: Bool { group.selected == node }
    private var measuredDelay: ProxyDelayResult? { model.delayResult(node, groupURL: group.testURL, connected: probe.isConnected) }

    var body: some View {
        HStack(spacing: 0) {
            if group.canSelect {
                Button { Task { await model.selectNode(node, group: group, using: probe) } } label: { memberLabel }
                    .buttonStyle(.plain)
                    .disabled(model.busy)
                    .accessibilityLabel(NodeDisplay.name(node))
                    .accessibilityIdentifier("node-\(group.name)-\(node)")
                    .accessibilityValue(selected ? "已选中" : "未选中")
            } else { memberLabel }
            Button { detail = NodeDetailDestination(groupName: group.name, node: node) } label: {
                Image(systemName: "info.circle")
                    .foregroundStyle(.blue)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("查看 \(NodeDisplay.name(node)) 详情")
            .accessibilityIdentifier("node-info-\(group.name)-\(node)")
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 4))
    }

    private var memberLabel: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark")
                .font(.body.weight(.semibold))
                .foregroundStyle(.blue)
                .frame(width: 20)
                .opacity(selected ? 1 : 0)
                .accessibilityHidden(true)
            if showIcons {
                Image(systemName: "network").foregroundStyle(.secondary).frame(width: 24)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: compactRows ? 1 : 3) {
                Text(NodeDisplay.name(node)).font(compactRows ? .subheadline : .body).lineLimit(1).truncationMode(.middle)
                Text(nodeProtocolLabel(model.nodeProtocol(node, connected: probe.isConnected), group: memberGroup))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if model.isTestingNode(node, groupURL: group.testURL) { ProgressView() }
            else if let delay = measuredDelay {
                Text(delay.displayText).font(.caption.monospacedDigit()).foregroundStyle(delay.displayColor)
            }
        }
        .frame(maxWidth: .infinity, minHeight: compactRows ? 44 : 58, alignment: .leading)
        .contentShape(Rectangle())
    }
}

extension ProxyDelayResult {
    var displayColor: Color {
        switch displayBand {
        case .fast: .green
        case .moderate: .orange
        case .slow: .red
        case .unavailable: .gray
        }
    }
}

private func nodeProtocolLabel(_ type: String?, group: LibraryNodeGroup?) -> String {
    if let group { return "策略组 · \(group.kind.label)" }
    guard let type, !type.isEmpty else { return "协议未知" }
    let labels = ["ss": "Shadowsocks", "ssr": "ShadowsocksR", "anytls": "AnyTLS", "vmess": "VMess",
                  "vless": "VLESS", "trojan": "Trojan", "tuic": "TUIC", "hysteria2": "Hysteria2",
                  "wireguard": "WireGuard", "socks5": "SOCKS5", "http": "HTTP", "direct": "Direct",
                  "reject": "Reject"]
    return labels[type.lowercased()] ?? type
}

struct NodeDetailView: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var probe: ProbeModel
    let groupName: String
    let node: String
    @State private var selectionError: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let groups = model.nodeGroups(connected: probe.isConnected)
        let group = groups.first { $0.name == groupName }
        let memberGroup = groups.first { $0.name == node }
        let measuredDelay = model.delayResult(node, groupURL: group?.testURL, connected: probe.isConnected)
        List {
            Section {
                HStack {
                    Image(systemName: "network").font(.largeTitle).foregroundStyle(.blue)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(NodeDisplay.name(node)).font(.title3.bold()).lineLimit(1).truncationMode(.middle)
                        Text(group?.selected == node ? "当前选中" : group?.canSelect == true ? "可供选择" : "组内成员").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.isTestingNode(node, groupURL: group?.testURL) { ProgressView() }
                    else if let delay = measuredDelay { Text(delay.displayText).font(.headline.monospacedDigit()).foregroundStyle(delay.displayColor) }
                }.padding(.vertical, 12)
            }
            Section("节点信息") {
                LabeledContent("协议", value: nodeProtocolLabel(model.nodeProtocol(node, connected: probe.isConnected), group: memberGroup))
                LabeledContent("所属策略组", value: NodeDisplay.name(groupName))
                LabeledContent("最近延迟", value: measuredDelay?.displayText ?? "尚未测试")
            }
            Section {
                if model.isTestingDelays {
                    Button("取消测速", systemImage: "stop.circle") {
                        Task { await model.cancelDelay(using: probe) }
                    }
                } else {
                    Button("重新测试延迟", systemImage: "gauge.with.dots.needle.50percent") { Task { await model.testDelay(node, groupName: groupName, using: probe) } }
                        .disabled(!probe.isConnected)
                }
                if let group, group.canSelect {
                    Button(memberGroup == nil ? "使用此节点" : "选择此策略组", systemImage: "checkmark.circle") {
                        Task { selectionError = await model.selectNode(node, group: group, using: probe) }
                    }.disabled(group.selected == node || model.busy)
                    Text(probe.isConnected ? "新连接会使用所选出口，已有连接保持原出口。" : model.selectedProfile?.overview?.storeSelected == false ? "离线选择在下次连接时生效，保留至本次应用退出。" : "离线选择保存在本机，下次连接时生效。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let selectionError { Text(selectionError).font(.footnote).foregroundStyle(.red) }
        }.navigationTitle(NodeDisplay.name(node)).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭", systemImage: "xmark") { dismiss() }
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("node-detail-close")
                }
            }
    }
}

private struct ProfileGroupsView: View {
    let groups: [YAMLProxyGroup]

    var body: some View {
        List(groups.indices, id: \.self) { index in
            let group = groups[index]
            DisclosureGroup {
                if group.members.isEmpty {
                    Text("此配置未列出成员").foregroundStyle(.secondary)
                } else {
                    ForEach(group.members, id: \.self) { Text(NodeDisplay.name($0)).lineLimit(1).truncationMode(.middle) }
                }
            } label: {
                LabeledContent(NodeDisplay.name(group.name), value: "\(DisplayFormat.integer(group.members.count)) 个")
            }
        }
        .navigationTitle("策略组")
    }
}
