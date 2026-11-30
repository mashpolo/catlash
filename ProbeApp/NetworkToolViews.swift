import SwiftUI

@MainActor
private final class DiagnosticTask<Value: Sendable>: ObservableObject {
    @Published private(set) var result: Value?
    @Published private(set) var error: String?
    @Published private(set) var running = false
    private var task: Task<Void, Never>?
    private var generation: UInt64 = 0

    deinit { task?.cancel() }

    func run(_ operation: @escaping @Sendable () async throws -> Value) {
        cancel()
        let request = generation
        result = nil; error = nil; running = true
        task = Task { [weak self] in
            do {
                let value = try await operation()
                guard !Task.isCancelled, let self, request == self.generation else { return }
                self.result = value; self.running = false; self.task = nil
            } catch {
                guard !Task.isCancelled, let self, request == self.generation else { return }
                self.error = error.localizedDescription; self.running = false; self.task = nil
            }
        }
    }

    func cancel() {
        generation &+= 1
        task?.cancel(); task = nil
        if running { error = "已取消" }
        running = false
    }
}

private extension ProbeModel {
    var diagnosticRouteDescription: String {
        guard isConnected else { return "直连（本机出口）" }
        switch activeRouteIsDiagnostic {
        case true: return "诊断 VPN（仅接管 1.1.1.1）"
        case false: return "经由 VPN（按配置分流）"
        case nil: return "VPN 已连接，路由范围待确认"
        }
    }
}

struct NetworkQualityView: View {
    @ObservedObject var model: ProbeModel
    @ObservedObject var library: LibraryModel
    @AppStorage("diagnosticDownloadURL") private var downloadURL = ""
    @AppStorage("diagnosticUploadURL") private var uploadURL = ""
    @StateObject private var request = DiagnosticTask<HTTPQualityResult>()
    @State private var stage: HTTPQualityStage?
    @State private var startedAt = Date()
    @State private var testedRoute: String?
    @Environment(\.scenePhase) private var scenePhase

    private var usesDefaultServer: Bool { downloadURL.isEmpty && uploadURL.isEmpty }

    var body: some View {
        Form {
            Section {
                LabeledContent("VPN 状态", value: model.statusText)
                Button(request.running ? "取消测试" : "开始测试") {
                    if request.running {
                        request.cancel()
                    } else {
                        let download = usesDefaultServer ? "https://mensura.cdn-apple.com/api/v1/gm/large" : downloadURL
                        let upload = usesDefaultServer ? "https://mensura.cdn-apple.com/api/v1/gm/slurp" : uploadURL
                        stage = nil
                        startedAt = .now
                        testedRoute = model.diagnosticRouteDescription
                        request.run {
                            try await NetworkDiagnostics.quality(download: download, upload: upload) { nextStage in
                                await MainActor.run {
                                    if !Task.isCancelled { stage = nextStage }
                                }
                            }
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("network-quality-start")
                if request.running { ProgressView(stage?.label ?? "正在准备测试…") }
                if let error = request.error { Text(error).foregroundStyle(.red) }
            } footer: {
                Text("通过当前网络测量延迟、下载和上传，收发各最多 2 MiB。")
            }
            Section {
                DisclosureGroup {
                    LabeledContent("下载地址") {
                        TextField("HTTPS 下载地址", text: $downloadURL).keyboardType(.URL)
                    }
                    LabeledContent("上传地址") {
                        TextField("HTTPS 上传地址（POST）", text: $uploadURL).keyboardType(.URL)
                    }
                    if !usesDefaultServer {
                        Button("恢复默认服务器") {
                            downloadURL = ""
                            uploadURL = ""
                        }
                    }
                } label: {
                    LabeledContent("测速服务器", value: usesDefaultServer ? "Apple" : "自定义")
                }
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .multilineTextAlignment(.trailing)
                .disabled(request.running)
            }
            if let result = request.result {
                Section("HTTP 测量结果") {
                    LabeledContent("测试时间", value: DisplayFormat.dateTime(startedAt))
                    LabeledContent("测试通道", value: testedRoute ?? model.diagnosticRouteDescription)
                    HStack {
                        ToolMetric(title: "下载", value: speed(result.downloadBytesPerSecond), symbol: "arrow.down", color: .blue)
                        ToolMetric(title: "上传", value: speed(result.uploadBytesPerSecond), symbol: "arrow.up", color: .cyan)
                    }
                    LabeledContent("平均请求延迟") {
                        milliseconds(result.averageLatency) { ProxyDelayResult.measured(Int64($0)).displayColor }
                    }
                    LabeledContent("相邻请求抖动") {
                        milliseconds(result.jitter) { $0 < 20 ? .green : $0 < 50 ? .orange : .red }
                    }
                    LabeledContent("延迟请求失败率", value: String(format: "%.0f%%", result.failurePercent))
                    if !result.errors.isEmpty {
                        Text(result.errors.joined(separator: "\n")).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                NavigationLink { NodeLibraryView(model: library, probe: model) } label: {
                    ClientRow(title: "节点延迟", symbol: "point.3.connected.trianglepath.dotted")
                }
            }
        }
        .clientTabBarClearance()
        .navigationTitle("网络质量").navigationBarTitleDisplayMode(.inline)
        .onChange(of: model.isConnected) { _, _ in if request.running { request.cancel() } }
        .onDisappear { request.cancel() }
        .onChange(of: scenePhase) { _, phase in if phase != .active { request.cancel() } }
    }

    private func speed(_ value: Double?) -> String {
        value.map { String(format: "%.2f Mbit/s", $0 * 8 / 1_000_000) } ?? "—"
    }
    @ViewBuilder private func milliseconds(_ value: Double?, color: (Double) -> Color) -> some View {
        if let value {
            Text(String(format: "%.1f ms", value)).monospacedDigit().foregroundStyle(color(value))
        } else {
            Text("未测得").foregroundStyle(.secondary)
        }
    }
}

private extension HTTPQualityStage {
    var label: String {
        switch self {
        case let .latency(sample, total): "正在测量延迟（\(sample)/\(total)）"
        case .download: "正在测量下载速度…"
        case .upload: "正在测量上传速度…"
        }
    }
}

struct DNSQueryView: View {
    @ObservedObject var model: ProbeModel
    @State private var domain = "example.com"
    @State private var recordType = DNSDiagnosticType.a
    @State private var server = "1.1.1.1"
    @State private var port = "53"
    @StateObject private var request = DiagnosticTask<DNSDiagnosticResult>()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Form {
            Section("查询") {
                LabeledContent("域名") {
                    TextField("域名", text: $domain).multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                Picker("记录类型", selection: $recordType) {
                    ForEach(DNSDiagnosticType.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                LabeledContent("服务器") {
                    TextField("DNS 服务器", text: $server).multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                LabeledContent("端口") {
                    TextField("端口", text: $port).multilineTextAlignment(.trailing).keyboardType(.numberPad)
                }
            }.disabled(request.running)
            Section {
                LabeledContent("VPN 状态", value: model.statusText)
                Text("通过 UDP 查询指定服务器。连接 VPN 时，配置中的 DNS 规则可能接管查询。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button(request.running ? "取消查询" : "查询") {
                    if request.running { request.cancel() }
                    else {
                        let domain = domain, type = recordType, server = server, port = port
                        request.run {
                            guard let value = UInt16(port), value > 0 else { throw NetworkDiagnosticError.invalidInput("端口必须是 1–65535。") }
                            return try await NetworkDiagnostics.dns(domain: domain, type: type, server: server, port: value)
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("dns-query")
                if request.running { ProgressView("正在查询…") }
            }
            Section {
                if let error = request.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                else if let result = request.result {
                    LabeledContent("DNS 返回码") {
                        Text(RuntimeDisplay.dnsCode(result.responseCode))
                            .foregroundStyle(result.responseCode == 0 ? Color.primary : .orange)
                    }
                    LabeledContent("回答数量", value: String(result.answerCount))
                    if result.addresses.isEmpty {
                        Text("没有此类型的地址记录。").accessibilityIdentifier("dns-result")
                    }
                    ForEach(Array(result.addresses.enumerated()), id: \.offset) { _, address in
                        DNSAnswerRow(text: address, isFakeIP: RuntimeDisplay.isFakeIPAddress(address))
                            .accessibilityIdentifier("dns-result")
                    }
                } else { Text("尚未查询").foregroundStyle(.secondary) }
            } header: {
                Text("查询结果")
            } footer: {
                if request.result?.addresses.contains(where: RuntimeDisplay.isFakeIPAddress) == true {
                    Text(DNSAnswerRow.fakeIPExplanation)
                }
            }
        }
        .clientTabBarClearance()
        .navigationTitle("DNS 查询").navigationBarTitleDisplayMode(.inline)
        .onDisappear { request.cancel() }
        .onChange(of: scenePhase) { _, phase in if phase != .active { request.cancel() } }
    }
}

struct DNSAnswerRow: View {
    static let fakeIPExplanation = "Fake-IP 是 VPN 的 DNS 为域名分配的虚拟地址。"
    let text: String
    let isFakeIP: Bool

    var body: some View {
        if isFakeIP {
            ViewThatFits(in: .horizontal) {
                HStack {
                    answer
                    FakeIPBadge()
                }
                VStack(alignment: .leading) {
                    answer
                    FakeIPBadge()
                }
            }
        } else {
            answer
        }
    }

    private var answer: some View {
        Text(text).font(.callout.monospaced()).textSelection(.enabled)
    }

}

struct STUNView: View {
    @ObservedObject var model: ProbeModel
    @State private var server = "stun.cloudflare.com"
    @State private var port = "3478"
    @StateObject private var request = DiagnosticTask<STUNDiagnosticResult>()
    @State private var testedRoute: String?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Form {
            Section("STUN 服务器") {
                LabeledContent("服务器") {
                    TextField("服务器地址", text: $server).multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                LabeledContent("端口") {
                    TextField("UDP 端口", text: $port).keyboardType(.numberPad).multilineTextAlignment(.trailing)
                }
            }.disabled(request.running)
            Section {
                LabeledContent("VPN 状态", value: model.statusText)
                Text("通过当前网络查询 UDP 映射地址和端口。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button(request.running ? "取消检测" : "开始检测") {
                    if request.running {
                        request.cancel()
                        testedRoute = nil
                    } else {
                        testedRoute = model.diagnosticRouteDescription
                        let server = server, port = port
                        request.run {
                            guard let value = UInt16(port), value > 0 else { throw NetworkDiagnosticError.invalidInput("端口必须是 1–65535。") }
                            return try await NetworkDiagnostics.stun(server: server, port: value)
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("stun-start")
                if request.running { ProgressView("等待服务器响应…") }
                if let error = request.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            }
            Section("检测结果") {
                LabeledContent("检测通道", value: (request.running || request.result != nil ? testedRoute : nil) ?? model.diagnosticRouteDescription)
                if let result = request.result {
                    LabeledContent("UDP 可达性") {
                        Label("已收到有效响应", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(Color.accentColor)
                    }
                    LabeledContent("映射地址", value: result.address)
                    LabeledContent("映射端口", value: String(result.port))
                }
                ClientLearnMoreDisclosure {
                    Text("映射地址是服务器看到的出口地址。要进一步判断 NAT 类型，需要使用支持 RFC 5780 的服务器。")
                }
            }
        }
        .clientTabBarClearance()
        .navigationTitle("STUN 与 NAT").navigationBarTitleDisplayMode(.inline)
        .onChange(of: model.isConnected) { _, _ in if request.running { request.cancel() } }
        .onDisappear { request.cancel() }
        .onChange(of: scenePhase) { _, phase in if phase != .active { request.cancel() } }
    }
}

struct ToolMetric: View {
    let title: String
    let value: String
    let symbol: String
    var color: Color = .blue

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: symbol).font(.caption).foregroundStyle(color)
            Text(value).font(.title2.bold()).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
    }
}
