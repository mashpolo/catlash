import Foundation

enum NodeDisplay {
    private static let regionalIndicators: ClosedRange<UInt32> = 0x1F1E6...0x1F1FF

    static func name(_ raw: String) -> String {
        if raw.first == "[", let end = raw.firstIndex(of: "]") {
            let suffix = raw[raw.index(after: end)...].trimmingCharacters(in: .whitespaces)
            if !suffix.isEmpty { return flags(suffix) }
        }
        return flags(raw)
    }

    static func matches(_ raw: String, search: String) -> Bool {
        if search.isEmpty || raw.localizedCaseInsensitiveContains(search) { return true }
        guard containsRegionalIndicator(raw) else { return false }
        let displayed = name(raw)
        if displayed.localizedCaseInsensitiveContains(search) { return true }
        // Region codes are searchable even on devices that can display the flag.
        return flags(displayed, canRender: { _ in false }).localizedCaseInsensitiveContains(search)
    }

    private static func containsRegionalIndicator(_ text: String) -> Bool {
        text.unicodeScalars.contains { regionalIndicators.contains($0.value) }
    }

    static func flags(_ text: String, canRender: (Character) -> Bool = { _ in true }) -> String {
        guard containsRegionalIndicator(text) else { return text }
        var result = ""
        for index in text.indices {
            let character = text[index]
            let scalars = character.unicodeScalars
            guard scalars.count == 2, scalars.allSatisfy({ regionalIndicators.contains($0.value) }),
                  character == "🇹🇼" || !canRender(character) else {
                result.append(character)
                continue
            }
            for indicator in scalars {
                result.unicodeScalars.append(Unicode.Scalar(65 + indicator.value - 0x1F1E6)!)
            }
            let next = text.index(after: index)
            if next < text.endIndex, text[next].isLetter || text[next].isNumber { result.append(" ") }
        }
        return result
    }
}

extension Array where Element == LibraryNodeGroup {
    var indexedByName: [String: LibraryNodeGroup] {
        Dictionary(map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    }
}

enum NodeGroupKind: Equatable {
    case manual, latency, fallback, balanced, other(String)

    init(_ type: String) {
        switch type.lowercased() {
        case "select", "selector": self = .manual
        case "url-test", "urltest": self = .latency
        case "fallback": self = .fallback
        case "load-balance", "loadbalance": self = .balanced
        default: self = .other(type)
        }
    }

    var label: String {
        switch self {
        case .manual: "手动选择"
        case .latency: "自动测速"
        case .fallback: "故障转移"
        case .balanced: "负载均衡"
        case .other(let type): type
        }
    }

    var unselectedLabel: String {
        switch self {
        case .latency: "连接后自动测速选择"
        case .fallback: "连接后选择可用节点"
        case .balanced: "按连接分配"
        default: "尚未选择"
        }
    }
}

extension YAMLProxyGroup {
    func offlineSelection(saved: String?) -> String? {
        let pending = hasUnresolvedProviders == true
        switch NodeGroupKind(type ?? "") {
        case .manual:
            for candidate in [saved, defaultSelected].compactMap({ $0 }) {
                if !candidate.isEmpty && (pending || members.contains(candidate)) { return candidate }
            }
            return members.first
        case .latency, .fallback:
            return !pending && members.count == 1 ? members.first : nil
        case .balanced, .other:
            return nil
        }
    }
}

extension LibraryNodeGroup {
    var kind: NodeGroupKind { NodeGroupKind(type) }

    // The leaf's group supplies the test URL used for its measurements.
    func selectedLeaf(in groups: [String: LibraryNodeGroup]) -> (name: String, testURL: String?)? {
        var visited = Set<String>()
        var group = self
        for _ in 0..<32 {
            guard visited.insert(group.name).inserted, let selection = group.selected else { return nil }
            guard let next = groups[selection] else {
                return (selection, group.testURL)
            }
            group = next
        }
        return nil
    }
}

enum NodeDelayBand {
    case fast, moderate, slow, unavailable
}

extension ProxyDelayResult {
    var displayBand: NodeDelayBand {
        switch self {
        case .measured(let value) where value < 200: .fast
        case .measured(let value) where value <= 500: .moderate
        case .measured: .slow
        case .timedOut, .failed: .unavailable
        }
    }

    var displayText: String { displayBand == .unavailable ? "超时" : text }
}

struct NodeDelaySummary {
    let finishedAt = Date()
    let available: Int
    let total: Int
}
