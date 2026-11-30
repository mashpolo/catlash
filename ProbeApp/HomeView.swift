import SwiftUI

private enum HomeDestination: Hashable { case profile(String), profiles, recovery, traffic, rules, effectiveConfiguration }

private let routingModes = [
    (value: "rule", title: "规则", symbol: "list.bullet.rectangle"),
    (value: "global", title: "全局", symbol: "globe"),
    (value: "direct", title: "直连", symbol: "arrow.up.right.circle")
]

struct HomeView: View {
    @ObservedObject var model: ProbeModel
    @ObservedObject var library: LibraryModel
    @Binding var selectedTab: AppTab
    @State private var ruleCount: Int?
    private var preparing: Bool { model.connectionPreparationTask != nil }
    @State private var showRecovery = false
    @State private var showExitIP = false
    @AppStorage("hideExitIP") private var hideExitIP = false

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                connectionCard
                if model.isConnected, let runningID = model.activeRuntimeProfileID,
                   library.syncDeletedProfileIDs.contains(runningID),
                   !library.profiles.contains(where: { $0.id == runningID }) {
                    Text("运行配置已从同步目录删除，现有 VPN 会话继续运行。选择其他配置后再切换。")
                        .font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("home-running-profile-deleted")
                }
                if preparing || library.isUpdatingConfiguration {
                    Text(library.preparationMessage.isEmpty ? "正在准备配置…" : library.preparationMessage)
                        .font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("connection-preparation-progress")
                } else if (model.isStarting || model.isConnecting) && !model.message.isEmpty {
                    Text(model.message).font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("connection-startup-progress")
                } else if let failure = model.connectionFailure {
                    Text(failure).font(.footnote).foregroundStyle(.red)
                        .textSelection(.enabled).accessibilityIdentifier("connection-failure")
                }
                if model.isConnected, let resources = model.resourceStatus, resources.operationID == nil {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(resources.message)
                            .font(.footnote).foregroundStyle(.secondary)
                            .accessibilityIdentifier("connection-resource-status")
                        if resources.phase == .failed {
                            Button("重试资源", systemImage: "arrow.clockwise") {
                                Task { await model.retryResources() }
                            }
                            .font(.footnote)
                            .accessibilityIdentifier("connection-resource-retry")
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                modeCard
                Button { selectedTab = .nodes } label: {
                    ClientCard { homeRow(title: "代理", detail: library.proxyOverview(connected: model.isConnected), symbol: "server.rack") }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("home-nodes")
                if model.isConnected || model.exitIP.isLoading {
                    exitIPCard
                }
                if model.isConnected {
                    HStack(spacing: 12) {
                        trafficCard("上传", symbol: "arrow.up", color: .secondary, rate: model.runtime.uploadRateText, total: model.runtime.uploadTotalText)
                        trafficCard("下载", symbol: "arrow.down", color: .accentColor, rate: model.runtime.downloadRateText, total: model.runtime.downloadTotalText)
                    }
                }
                NavigationLink(value: HomeDestination.rules) {
                    ClientCard { homeRow(title: "规则", detail: ruleCount.map { "\($0) 条规则" } ?? "浏览、搜索与编辑配置规则", symbol: "list.bullet.rectangle") }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("home-rules")
                NavigationLink(value: HomeDestination.effectiveConfiguration) {
                    ClientCard { homeRow(title: "查看生效中的配置", detail: "查看 VPN 当前使用的配置内容", symbol: "doc.text.magnifyingglass") }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("home-effective-configuration")
                if !ProbeModel.supportsVPN {
                    Text("模拟器支持配置、节点与同步管理。VPN 连接需在 iPhone 上验证。")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 24)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .background(ClientPalette.background)
        .navigationTitle("Catlash")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: library.selectedProfile?.revisionSHA) {
            ruleCount = nil
            guard library.selectedProfile != nil else { return }
            let count = try? await library.loadRules().document.rules.count
            if !Task.isCancelled { ruleCount = count }
        }
        .navigationDestination(for: HomeDestination.self) { destination in
            switch destination {
            case .profile(let id):
                if let profile = library.profiles.first(where: { $0.id == id }) {
                    ProfileDetailView(model: library, probe: model, profile: profile)
                } else {
                    ContentUnavailableView("配置文件已移除", systemImage: "doc")
                }
            case .profiles: ProfileLibraryView(model: library, probe: model)
            case .recovery: ConnectionRecoveryView(model: model, library: library)
            case .traffic: TrafficStatusView(model: model)
            case .rules: RuleLibraryView(model: library)
            case .effectiveConfiguration: EffectiveConfigurationView(model: model, library: library)
            }
        }
        .sheet(isPresented: $showExitIP) { NavigationStack { ExitIPDetailView(model: model, library: library) } }
        .navigationDestination(isPresented: $showRecovery) { ConnectionRecoveryView(model: model, library: library) }
    }

    private var connectionCard: some View {
        ClientCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(connectionBadgeText, systemImage: "waveform.path.ecg")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(connectionBadgeColor)
                        if let profile = library.selectedProfile {
                            NavigationLink(value: HomeDestination.profile(profile.id)) {
                                Text(profile.displayName).font(.title3.bold()).lineLimit(2)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("当前配置，" + profile.displayName)
                            .accessibilityIdentifier("home-current-profile")
                        } else {
                            Text("尚未选择配置").font(.title3.bold())
                        }
                    }
                    Spacer(minLength: 0)
                    Button { model.toggleSelectedConnection(using: library) { showRecovery = true } } label: {
                        ZStack {
                            ConnectionFlower().fill(Color.accentColor.gradient)
                            if preparing || model.isStarting || model.isConnecting {
                                ProgressView().tint(.white).controlSize(.large)
                            } else {
                                Image(systemName: model.isConnected ? "pause.fill" : "power")
                                    .font(.title.weight(.semibold)).foregroundStyle(.white)
                            }
                        }
                        .frame(width: 72, height: 72)
                        .shadow(color: Color.accentColor.opacity(0.22), radius: 12, y: 6)
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.canToggleSelectedConnection(using: library))
                    .accessibilityLabel(model.connectionActionTitle)
                    .accessibilityIdentifier("home-connect")
                }
                if model.isConnected {
                    Text(model.activeRuntimeScope ?? "正在读取实际运行范围…")
                        .font(.caption2).foregroundStyle(.secondary)
                        .accessibilityIdentifier("home-runtime-scope")
                }
                Divider()
                HStack {
                    NavigationLink(value: HomeDestination.profiles) {
                        Label("配置库", systemImage: "folder")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .accessibilityIdentifier("home-profiles")
                    Divider().frame(height: 20)
                    NavigationLink(value: HomeDestination.recovery) {
                        Label("连接详情", systemImage: "info.circle")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .accessibilityIdentifier("home-recovery")
                }
                .font(.subheadline.weight(.semibold))
            }
        }
    }

    private var exitIPCard: some View {
        ClientCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("出口 IP", systemImage: "globe").font(.subheadline.weight(.semibold))
                    Spacer()
                    Button { model.refreshExitIP(forceRefresh: true) } label: {
                        Image(systemName: "arrow.clockwise").frame(width: 36, height: 36)
                    }
                    .disabled(!model.isConnected || model.exitIP.isLoading)
                    .accessibilityLabel("刷新出口 IP")
                    .accessibilityIdentifier("home-ip-refresh")
                }
                Button { showExitIP = true } label: {
                    HStack(spacing: 12) {
                        if model.exitIP.isLoading {
                            ProgressView().accessibilityLabel("正在检测出口 IP")
                        } else if let country = model.exitIP.result?.countryCode {
                            Text(country).font(.headline)
                                .frame(width: 42, height: 48)
                                .background(Color.secondary.opacity(0.12), in: ConnectionFlower())
                                .accessibilityIdentifier("home-ip-country")
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text(exitIPTitle)
                                .font(.title3.bold()).monospacedDigit()
                                .foregroundStyle(model.exitIP.result?.qualityDetails?.level.color ?? .primary)
                                .lineLimit(2).minimumScaleFactor(0.75)
                                .accessibilityIdentifier("home-exit-ip")
                            if let result = model.exitIP.result {
                                HStack {
                                    Text(result.addressFamily).accessibilityIdentifier("home-ip-family")
                                    ipBadge(result.networkType)
                                    ipBadge("质量 " + result.quality)
                                        .foregroundStyle(result.qualityDetails?.level.color ?? .primary)
                                        .accessibilityIdentifier("home-ip-quality")
                                }
                                .font(.caption2)
                                Text(result.organization ?? "—").font(.caption).foregroundStyle(.secondary)
                                    .accessibilityIdentifier("home-ip-organization")
                            }
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("home-ip-details")
            }
        }
    }

    private var exitIPTitle: String {
        if let result = model.exitIP.result { return hideExitIP ? "*****" : result.ip }
        if !model.isConnected { return "连接后检测 IP" }
        if model.exitIP.isLoading { return "正在检测 IP…" }
        return model.exitIP.error == nil ? "等待检测 IP" : "IP 检测失败"
    }

    private func ipBadge(_ title: String) -> some View {
        Text(title).font(.caption2.weight(.semibold))
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var modeCard: some View {
        VStack(spacing: 6) {
            HStack(spacing: 4) {
                ForEach(routingModes, id: \.value) { mode, title, symbol in
                    Button {
                        Task { await library.setRoutingMode(mode, using: model) }
                    } label: {
                        Label(title, systemImage: symbol)
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity).padding(.vertical, 13)
                            .foregroundStyle(currentMode == mode ? Color.white : Color.primary)
                            .background(currentMode == mode ? Color.accentColor : Color.secondary.opacity(0.05),
                                        in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(!library.loaded || library.busy || (model.isConnected && library.catalog?.proxies.contains(where: { $0.name == "GLOBAL" }) != true))
                    .accessibilityIdentifier("home-mode-" + mode)
                    .accessibilityAddTraits(currentMode == mode ? .isSelected : [])
                }
            }
            .padding(5)
            .background(ClientPalette.surface, in: RoundedRectangle(cornerRadius: ClientPalette.cardRadius, style: .continuous))
            if library.requestedMode != nil {
                HStack(spacing: 6) { ProgressView(); Text("正在切换模式…").font(.caption) }
            } else if let error = library.modeError {
                Text(error).font(.caption).foregroundStyle(.red).accessibilityIdentifier("home-mode-error")
            } else if !model.isConnected {
                if let selection = routingModes.first(where: { $0.value == library.preferredMode }) {
                    Text("已预选\(selection.title)模式，连接时生效").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("可预选连接时使用的模式").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func trafficCard(_ title: String, symbol: String, color: Color, rate: String, total: String) -> some View {
        NavigationLink(value: HomeDestination.traffic) {
            ClientCard {
                VStack(alignment: .leading, spacing: 10) {
                    Label(title, systemImage: symbol).font(.subheadline).foregroundStyle(color)
                    Text(rate).font(.title2.weight(.bold)).monospacedDigit().foregroundStyle(.primary)
                        .lineLimit(1).minimumScaleFactor(0.7)
                        .accessibilityIdentifier(title == "上传" ? "home-upload-rate" : "home-download-rate")
                    Text("累计 " + total).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier(title == "上传" ? "home-upload-total" : "home-download-total")
                        .accessibilityValue(model.runtime.snapshot.map { String(title == "上传" ? $0.uploadTotal : $0.downloadTotal) } ?? "未采集")
                    if !model.runtime.isFresh {
                        Text(model.isConnected ? "等待有效采样" : "VPN 未连接").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func homeRow(title: String, detail: String, symbol: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.title2).foregroundStyle(.secondary).frame(width: 30)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).foregroundStyle(.primary)
                Text(detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }

    private var connectionBadgeText: String {
        guard model.isConnected else { return connectionStatus }
        switch model.activeRouteIsDiagnostic {
        case true: return "● 诊断模式（仅 1.1.1.1）"
        case false: return "● 运行中"
        default: return "正在确认路由范围"
        }
    }
    private var connectionBadgeColor: Color {
        guard model.isConnected, let diagnostic = model.activeRouteIsDiagnostic else { return .secondary }
        return diagnostic ? .orange : .green
    }
    private var connectionStatus: String { library.isUpdatingConfiguration ? "正在更新配置" : model.connectionStatusTitle }
    private var currentMode: String? { model.isConnected ? library.catalog?.mode.lowercased() : library.preferredMode ?? "rule" }
}

extension ProbeModel {
    fileprivate var connectionActionTitle: String {
        if connectionPreparationTask != nil || isStarting || isConnecting { return "取消连接" }
        return isConnected ? "断开连接" : "连接"
    }

    var connectionStatusTitle: String {
        if isConnected || isDisconnecting { return statusText }
        if connectionPreparationTask != nil { return "准备配置" }
        if isStarting { return "正在启动" }
        return isConnecting ? statusText : "未连接"
    }

    fileprivate func profileTitle(in library: LibraryModel) -> String {
        guard isConnected else { return library.selectedProfile?.displayName ?? "导入 YAML 或添加订阅" }
        if let id = activeRuntimeProfileID {
            return library.profiles.first { $0.id == id }?.displayName ?? "运行中的 YAML 配置"
        }
        return activeRuntimeScope ?? "正在读取实际运行配置"
    }
}

struct ConnectionRecoveryView: View {
    @ObservedObject var model: ProbeModel
    @ObservedObject var library: LibraryModel
    @AppStorage("hideExitIP") private var hideExitIP = false
    @State private var confirmDisconnect = false

    var body: some View {
        Form {
            Section {
                Label(model.connectionStatusTitle, systemImage: model.isConnected ? "checkmark.shield" : "network")
                if let failure = model.connectionFailure {
                    Text(failure).foregroundStyle(.red).textSelection(.enabled)
                } else if (model.isStarting || model.isConnecting) && !model.message.isEmpty {
                    Text(model.message).font(.footnote).foregroundStyle(.secondary)
                }
                if model.isConnected {
                    Button("断开 VPN", role: .destructive) { confirmDisconnect = true }
                } else {
                    Button(model.connectionActionTitle) { model.toggleSelectedConnection(using: library) }
                        .disabled(!model.canToggleSelectedConnection(using: library))
                        .accessibilityIdentifier("details-connect")
                }
            }
            if model.isConnected {
                Section("当前会话") {
                    LabeledContent("连接时长") {
                        if let since = model.connectedSince { Text(since, style: .timer).monospacedDigit() }
                        else { Text("—") }
                    }
                    LabeledContent("运行配置", value: model.profileTitle(in: library))
                    LabeledContent("模式", value: routingModes.first { $0.value == library.catalog?.mode.lowercased() }?.title ?? "正在读取")
                    LabeledContent("出口 IP", value: model.exitIP.result.map { hideExitIP ? "*****" : $0.ip } ?? (model.exitIP.isLoading ? "正在检测" : "未取得"))
                    LabeledContent("地区", value: model.exitIP.result?.localizedRegion() ?? "—")
                }
                Section("本次内核会话流量") {
                    LabeledContent("上传速率", value: model.runtime.uploadRateText)
                    LabeledContent("下载速率", value: model.runtime.downloadRateText)
                    LabeledContent("累计上传", value: model.runtime.uploadTotalText)
                    LabeledContent("累计下载", value: model.runtime.downloadTotalText)
                    RuntimeStatusView(model: model)
                }
            }
            Section {
                NavigationLink("查看配置", destination: ProfileLibraryView(model: library, probe: model))
                NavigationLink("查看节点", destination: NodeLibraryView(model: library, probe: model))
                NavigationLink("基础连接诊断", destination: ConnectionView(model: model))
            }
        }
        .navigationTitle("连接详情").navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("断开当前 VPN？", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("断开 VPN", role: .destructive) { model.disconnect() }
        }
    }
}

private struct TrafficStatusView: View {
    @ObservedObject var model: ProbeModel
    var body: some View {
        Form {
            Section {
                LabeledContent("VPN 状态", value: model.statusText)
                RuntimeStatusView(model: model)
            }
            Section("实时速率") {
                LabeledContent("上传", value: model.runtime.uploadRateText)
                LabeledContent("下载", value: model.runtime.downloadRateText)
            }
            Section("本次内核会话累计") {
                LabeledContent("上传", value: model.runtime.uploadTotalText)
                LabeledContent("下载", value: model.runtime.downloadTotalText)
                Text("切换运行配置或重启内核后重新累计。首次采样只读取累计值，第二次采样开始显示速率。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }.navigationTitle("流量统计").navigationBarTitleDisplayMode(.inline)
    }
}
