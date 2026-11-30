import SwiftUI

struct ActivityView: View {
    @ObservedObject var model: ProbeModel
    @ObservedObject var library: LibraryModel
    @State private var section: ActivitySection = .connections
    @State private var query = ""
    @State private var logLevel = RuntimeLogFilter.infoAndAbove
    @State private var connectionFilter = RuntimeConnectionFilter()
    @State private var confirmCloseAll = false

    private enum ActivitySection: String, CaseIterable {
        case connections = "连接", requests = "请求", logs = "日志"
    }

    var body: some View {
        List {
            Section {
                Picker("活动类型", selection: $section) {
                    ForEach(ActivitySection.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                    .accessibilityIdentifier("activity-sections")
            }.listRowBackground(Color.clear).listRowInsets(EdgeInsets())
            Section { RuntimeStatusView(model: model) }
            switch section {
            case .connections: connections
            case .requests: requests
            case .logs: logs
            }
        }
        .clientTabBarClearance()
        .navigationTitle("活动")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: section == .logs ? "搜索日志" : "搜索域名、地址、规则或节点")
        .confirmationDialog("关闭本次会话的全部活动连接？", isPresented: $confirmCloseAll, titleVisibility: .visible) {
            Button("关闭全部连接", role: .destructive) { Task { await model.runtime.closeAllConnections() } }
        } message: {
            Text("也会关闭未显示的活动连接。VPN 保持连接，应用之后可以建立新连接。")
        }
    }

    private var connections: some View {
        Group {
            Section {
                HStack {
                    ToolMetric(title: "活动连接", value: model.runtime.isFresh ? DisplayFormat.integer(model.runtime.snapshot?.activeCount ?? 0) : "—", symbol: "link")
                    ToolMetric(title: "实时下载", value: model.runtime.downloadRateText, symbol: "arrow.down")
                }
                Button("关闭全部活动连接", systemImage: "xmark.circle", role: .destructive) { confirmCloseAll = true }
                    .tint(.red)
                    .disabled(!model.runtime.isFresh || (model.runtime.snapshot?.activeCount ?? 0) == 0 || model.runtime.isClosingAllConnections)
                    .accessibilityIdentifier("runtime-close-all")
            }
            connectionFilters
            Section("TCP / UDP 连接") {
                if filteredConnections(activeOnly: true).isEmpty {
                    Text("暂无活动连接").foregroundStyle(.secondary)
                }
                connectionRows(filteredConnections(activeOnly: true))
                omittedRecords
            }
            Section("VPN 会话") {
                NavigationLink { ConnectionRecoveryView(model: model, library: library) } label: {
                    ClientRow(title: "连接详情", symbol: "shield.lefthalf.filled", detail: model.connectionStatusTitle, color: model.isConnected ? .green : .gray)
                }.accessibilityIdentifier("activity-connection-detail")
            }
        }
    }

    private var requests: some View {
        Group {
            connectionFilters
            Section {
                if filteredConnections(activeOnly: false).isEmpty {
                    Text("尚无请求记录").foregroundStyle(.secondary)
                }
                connectionRows(filteredConnections(activeOnly: false))
                omittedRecords
            } header: {
                Text("最近请求")
            } footer: {
                Text("按 TCP/UDP 连接记录目标、路由和结果；不解密 HTTPS 内容。记录仅保留在本次内核会话的有限缓存中。")
            }
        }
    }

    private var connectionFilters: some View {
        Section {
            DisclosureGroup("筛选与排序") {
                Picker("协议", selection: $connectionFilter.network) {
                    Text("全部").tag("")
                    Text("TCP").tag("tcp")
                    Text("UDP").tag("udp")
                }
                if section == .requests {
                    Picker("状态", selection: $connectionFilter.status) {
                        ForEach(RuntimeConnectionFilter.Status.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                }
                TextField("域名包含", text: $connectionFilter.host)
                TextField("来源地址包含", text: $connectionFilter.source)
                TextField("目标地址包含", text: $connectionFilter.destination)
                TextField("规则包含", text: $connectionFilter.rule)
                TextField("出口节点包含", text: $connectionFilter.proxy)
                Picker("排序", selection: $connectionFilter.order) {
                    ForEach(RuntimeConnectionFilter.Order.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Button("重置筛选与排序") { connectionFilter = RuntimeConnectionFilter(); query = "" }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .accessibilityIdentifier("runtime-connection-filters")
        }
    }

    private var logs: some View {
        Group {
            Section {
                Picker("日志级别", selection: $logLevel) {
                    ForEach(RuntimeLogFilter.allCases, id: \.self) { level in
                        Text(level.rawValue).tag(level)
                    }
                }
                .accessibilityIdentifier("activity-log-level")
                ShareLink(item: model.runtime.exportedLogs) {
                    Label("导出运行日志", systemImage: "square.and.arrow.up")
                }
                .disabled(model.runtime.snapshot?.logs.isEmpty != false)
                .accessibilityIdentifier("runtime-export-logs")
            }
            Section("内核运行日志") {
                if filteredLogs.isEmpty { Text("尚无运行日志").foregroundStyle(.secondary) }
                ForEach(filteredLogs) { entry in
                    RuntimeLogRow(entry: entry)
                }
                if let dropped = model.runtime.snapshot?.droppedLogs, dropped > 0 {
                    Text("缓存已省略 \(dropped) 条较早日志。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .id(model.runtime.snapshot?.sessionID)
            Section {
                NavigationLink { DiagnosticInboxView(model: model) } label: {
                    Label("生成诊断报告", systemImage: "doc.text.magnifyingglass")
                }
            }
        }
    }

    private var filteredLogs: [RuntimeLogEntry] {
        (model.runtime.snapshot?.logs ?? []).filter { entry in
            logLevel.includes(entry.level) && (query.isEmpty || entry.message.localizedCaseInsensitiveContains(query))
        }.reversed()
    }

    private func filteredConnections(activeOnly: Bool) -> [RuntimeConnection] {
        var filter = connectionFilter
        filter.query = query
        if activeOnly { filter.status = .active }
        return filter.apply(model.runtime.snapshot?.connections ?? [])
    }

    private func connectionRows(_ connections: [RuntimeConnection]) -> some View {
        ForEach(connections) { connection in
            NavigationLink { RuntimeConnectionDetailView(model: model, initial: connection) } label: {
                RuntimeConnectionRow(connection: connection)
            }
        }
    }

    @ViewBuilder private var omittedRecords: some View {
        if let dropped = model.runtime.snapshot?.droppedConnections, dropped > 0 {
            Text("缓存或显示数量限制已省略 \(dropped) 条连接记录，累计流量仍由内核统计。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

struct RuntimeStatusView: View {
    @ObservedObject var model: ProbeModel

    var body: some View {
        if let status {
            VStack(alignment: .leading, spacing: 6) {
                Text(status).font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("runtime-status")
                if let snapshot = model.runtime.snapshot {
                    Text("上次更新于 \(DisplayFormat.dateTime(RuntimeMonitor.date(snapshot.sampledAt)))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        if let message = model.runtime.actionMessage {
            Text(message).font(.footnote).textSelection(.enabled)
        }
    }

    private var status: String? {
        if !model.isConnected {
            return model.runtime.snapshot == nil ? "连接 VPN 后可查看记录。" : "VPN 已断开，显示上次记录。"
        }
        if let error = model.runtime.error { return "读取失败：\(error)" }
        if !model.runtime.isPolling { return "采样已暂停，返回前台后恢复。" }
        return model.runtime.isFresh ? nil : "正在读取内核数据…"
    }
}

private struct RuntimeLogRow: View {
    let entry: RuntimeLogEntry
    @State private var expanded = false

    var body: some View {
        Button {
            expanded.toggle()
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(entry.level.uppercased()).font(.caption.weight(.semibold))
                        .foregroundStyle(levelColor)
                    Spacer()
                    Text(RuntimeMonitor.date(entry.time), format: .dateTime.hour().minute().second())
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Text(NodeDisplay.flags(RuntimeDisplay.logMessage(entry.message)))
                    .font(.caption.monospaced())
                    .lineLimit(expanded ? nil : 3)
                    .textSelection(.enabled)
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(expanded ? "已展开" : "已折叠")
        .accessibilityIdentifier("runtime-log-\(entry.id)")
    }

    private var levelColor: Color {
        switch entry.level.lowercased() {
        case "warning", "warn": .orange
        case "error", "fatal": .red
        default: .secondary
        }
    }
}

private struct RuntimeConnectionRow: View {
    let connection: RuntimeConnection

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(connection.host.isEmpty ? connection.destination : connection.host).font(.headline).lineLimit(1)
                Spacer(minLength: 4)
                Text(connection.network.uppercased())
                    .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.quaternary, in: Capsule()).fixedSize()
            }
            Text(routeSummary)
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            HStack(spacing: 4) {
                Text("\(DisplayFormat.dateTime(RuntimeMonitor.date(connection.startedAt))) · ↑\(RuntimeMonitor.bytes(connection.upload)) ↓\(RuntimeMonitor.bytes(connection.download))")
                    .monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 2)
                Text(connection.error.isEmpty ? (connection.endedAt == 0 ? "活动中" : "已结束") : RuntimeDisplay.failureSummary(connection.error))
                    .foregroundStyle(connection.error.isEmpty ? Color.secondary : Color.red)
                    .lineLimit(1).fixedSize()
            }.font(.caption)
        }
        .padding(.vertical, 3)
    }

    private var routeSummary: String {
        let route = RuntimeDisplay.route(connection.rule)
        if route.policy == "REJECT", connection.proxy == "REJECT" { return "策略：拒绝" }
        let rule = NodeDisplay.flags(route.rule)
        let path = route.policy.map { rule + " → " + NodeDisplay.name($0) } ?? rule
        let node = connection.proxy.isEmpty ? "待确定" : NodeDisplay.name(connection.proxy)
        return path + " · " + node
    }
}

private struct RuntimeConnectionDetailView: View {
    @ObservedObject var model: ProbeModel
    let initial: RuntimeConnection
    @State private var confirmClose = false

    private var current: RuntimeConnection? {
        model.runtime.snapshot?.connections.first { $0.id == initial.id }
    }
    private var connection: RuntimeConnection { current ?? initial }

    var body: some View {
        List {
            Section { RuntimeStatusView(model: model) }
            Section("连接") {
                LabeledContent("协议", value: connection.network.uppercased())
                LabeledContent("来源", value: connection.source)
                LabeledContent("目标", value: connection.destination)
                if !connection.host.isEmpty { LabeledContent("域名", value: connection.host) }
                LabeledContent("出口", value: NodeDisplay.name(connection.proxy))
                LabeledContent("命中规则", value: NodeDisplay.flags(connection.rule))
                LabeledContent("开始时间", value: DisplayFormat.dateTime(RuntimeMonitor.date(connection.startedAt)))
                if connection.endedAt > 0 {
                    LabeledContent("结束时间", value: DisplayFormat.dateTime(RuntimeMonitor.date(connection.endedAt)))
                }
                if current == nil { Text("此记录已离开当前采样窗口，显示打开详情时的数据。") }
                if !connection.error.isEmpty { Text(NodeDisplay.flags(connection.error)).foregroundStyle(.red) }
            }.textSelection(.enabled)
            Section("有效载荷") {
                LabeledContent("上传", value: RuntimeMonitor.bytes(connection.upload))
                LabeledContent("下载", value: RuntimeMonitor.bytes(connection.download))
            }
            Section {
                Button("关闭此连接", systemImage: "xmark.circle", role: .destructive) { confirmClose = true }
                    .disabled(current == nil || connection.endedAt != 0 || !model.runtime.isFresh || model.runtime.closingConnections.contains(connection.id))
            }
        }
        .clientTabBarClearance()
        .navigationTitle("连接明细")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("关闭此连接？", isPresented: $confirmClose, titleVisibility: .visible) {
            Button("关闭连接", role: .destructive) {
                Task { await model.runtime.closeConnection(connection) }
            }
        }
    }
}
