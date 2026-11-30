import SwiftUI
import Darwin

struct ProxySharingView: View {
    @ObservedObject var model: ProbeModel
    @State private var status: ProxySharingStatus?
    @State private var addresses: [String]?
    @State private var endpoint = SharingEndpointFields(wifiIPv4: nil)
    @State private var username = ""
    @State private var password = ""
    @State private var busy = false
    @State private var message = ""
    @State private var generation = 0
    @Environment(\.scenePhase) private var scenePhase

    private var sharing: Bool { status?.enabled == true }
    private var needsCredentials: Bool { username.isEmpty || password.isEmpty }

    var body: some View {
        Form {
            Section {
                if model.isConnected {
                    LabeledContent("状态", value: status.map { $0.enabled ? "共享中" : "未启动" } ?? "未读取")
                    if status == nil && !message.isEmpty {
                        Button("重新读取共享状态") {
                            message = ""
                            Task { await refresh() }
                        }
                    }
                    if sharing {
                        ForEach(addresses ?? [], id: \.self) { Text("Wi-Fi IP：\($0)").font(.callout.monospaced()).textSelection(.enabled) }
                    }
                } else {
                    ClientDisconnectedBanner("连接 VPN 后才能向局域网设备共享代理。")
                }
            }
            Section("监听设置") {
                if let status, status.enabled {
                    LabeledContent("监听地址", value: status.listenAddress)
                    LabeledContent("HTTP 端口", value: String(status.httpPort))
                    LabeledContent("SOCKS5 端口", value: String(status.socksPort))
                } else {
                    LabeledContent("监听地址") {
                        TextField("监听 IP", text: $endpoint.listenAddress)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                    LabeledContent("HTTP 端口") {
                        TextField("HTTP 端口", text: $endpoint.httpPort).keyboardType(.numberPad)
                    }
                    LabeledContent("SOCKS5 端口") {
                        TextField("SOCKS5 端口", text: $endpoint.socksPort).keyboardType(.numberPad)
                    }
                }
            }
            .multilineTextAlignment(.trailing)
            .disabled(!model.isConnected || busy)
            if !sharing {
                Section {
                    LabeledContent("用户名") {
                        TextField("必填", text: $username)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .accessibilityLabel("用户名")
                    }
                    LabeledContent("密码") {
                        SecureField("必填", text: $password).accessibilityLabel("密码")
                    }
                } header: {
                    Text("身份验证")
                } footer: {
                    Text(needsCredentials ? "请填写用户名和密码以启用共享。" : "密码只用于本次启用。")
                }
                .multilineTextAlignment(.trailing)
                .disabled(!model.isConnected || busy)
            }
            Section {
                Button(sharing ? "停止共享" : "启用共享") {
                    let enable = !sharing
                    Task { await configure(enabled: enable) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.isConnected || status == nil || busy || (!sharing && needsCredentials))
                .accessibilityIdentifier("sharing-action")
                if busy { ProgressView() }
                if !message.isEmpty { Text(message).font(.footnote).textSelection(.enabled) }
            }
            ClientLearnMoreDisclosure {
                Text("同一局域网的设备可通过此 iPhone 的 Wi-Fi 地址和对应端口连接。支持 HTTP、HTTPS CONNECT 和 SOCKS5 TCP。共享流量使用当前分流规则，断开 VPN 或切换运行配置后共享停止。")
            }
        }
        .clientTabBarClearance()
        .navigationTitle("代理共享").navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .task(id: model.runtime.snapshot?.sessionID) { await refresh() }
        .onChange(of: model.isConnected) { _, _ in Task { await refresh() } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await refresh() } }
            else { generation += 1 }
        }
        .onDisappear { generation += 1 }
    }

    private func refresh() async {
        let currentAddresses = localAddresses()
        if addresses == nil { endpoint = SharingEndpointFields(wifiIPv4: currentAddresses.first) }
        addresses = currentAddresses
        generation += 1
        let ticket = generation
        status = nil
        guard model.isConnected else {
            message = ""
            return
        }
        do {
            let response = try await model.control(.init(action: .sharingStatus))
            guard ticket == generation, !Task.isCancelled else { return }
            status = response.sharing
            endpoint.refresh(from: status)
        } catch {
            guard ticket == generation, !Task.isCancelled else { return }
            status = nil
            message = "读取共享状态失败：\(error.localizedDescription)"
        }
    }

    private func configure(enabled: Bool) async {
        guard !busy else { return }
        guard !enabled || (!username.isEmpty && !password.isEmpty && (1...65535).contains(Int(endpoint.httpPort) ?? 0)
                           && (1...65535).contains(Int(endpoint.socksPort) ?? 0) && Int(endpoint.httpPort) != Int(endpoint.socksPort)) else {
            message = "请填写用户名、密码及两个不同的 1–65535 端口。"
            return
        }
        busy = true
        generation += 1
        let ticket = generation
        defer { busy = false }
        do {
            let submitted = endpoint
            let configuration = ProxySharingConfiguration(enabled: enabled, listenAddress: endpoint.listenAddress,
                httpPort: Int(endpoint.httpPort) ?? 7890, socksPort: Int(endpoint.socksPort) ?? 7891, username: username, password: password)
            let response = try await model.control(.init(action: .configureSharing, sharingConfiguration: configuration))
            guard ticket == generation else { return }
            status = response.sharing
            endpoint.refresh(from: status, replacing: submitted)
            password = ""
            message = status?.enabled == true ? "共享已启动。" : "共享已停止。"
        } catch {
            guard ticket == generation else { return }
            message = "共享设置失败：\(error.localizedDescription)"
            await refresh()
        }
    }
}

private func localAddresses() -> [String] {
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0 else { return [] }
    defer { freeifaddrs(first) }
    var result: [String] = []
    var current = first
    while let entry = current {
        defer { current = entry.pointee.ifa_next }
        guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == AF_INET,
              entry.pointee.ifa_flags & UInt32(IFF_UP) != 0,
              String(cString: entry.pointee.ifa_name).hasPrefix("en") else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
            result.append(String(cString: host))
        }
    }
    return result
}
