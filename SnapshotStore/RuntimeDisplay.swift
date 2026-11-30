import Foundation
import Network

enum RuntimeDisplay {
    private static let utcLogTime = Date.ISO8601FormatStyle(dateTimeSeparator: .space, timeZone: .gmt)
        .year().month().day().time(includingFractionalSeconds: false)
    private static let localLogTime: Date.ISO8601FormatStyle = {
        var style = utcLogTime
        style.timeZone = .autoupdatingCurrent
        return style
    }()

    static func isFakeIPAddress(_ address: String) -> Bool {
        guard let octets = IPv4Address(address)?.rawValue else { return false }
        return octets[0] == 198 && (18...19).contains(octets[1])
    }

    static func isFakeIPRecord(_ record: String) -> Bool {
        let fields = record.split(whereSeparator: \.isWhitespace)
        return fields.count == 5 && fields[3] == "A" && isFakeIPAddress(String(fields[4]))
    }

    static func dnsCode(_ code: Int) -> String {
        switch code {
        case 0: "NOERROR（成功）"
        case 2: "SERVFAIL"
        case 3: "NXDOMAIN"
        case 5: "REFUSED"
        default: "RCODE \(code)"
        }
    }

    static func route(_ raw: String) -> (rule: String, policy: String?) {
        switch raw {
        case "direct": return ("直连模式", "DIRECT")
        case "global": return ("全局模式", "GLOBAL")
        default: break
        }
        guard let first = raw.firstIndex(of: ",") else { return ("未记录", nil) }
        let type = raw[..<first]
        let fields = raw[raw.index(after: first)...]
        // Core telemetry appends an ellipsis after retaining 256 bytes. Its last
        // comma may then belong to a logical expression rather than a policy.
        let truncated = raw.hasSuffix("…") && raw.utf8.count > 256
        let separator = fields.lastIndex(of: ",")
        guard truncated || separator != nil else { return ("未记录", nil) }
        let payload = fields[..<(separator ?? fields.endIndex)]
        let policy = truncated ? nil : separator.map { String(fields[fields.index(after: $0)...]) }
        switch type.uppercased() {
        case "AND", "OR", "NOT": return ("逻辑规则", policy)
        case "MATCH": return ("默认规则", policy)
        default: return (String(payload.isEmpty ? type : payload), policy)
        }
    }

    static func failureSummary(_ error: String) -> String {
        let cause = (error.components(separatedBy: ": ").last ?? error).lowercased()
        if cause.contains("closed pipe") || cause.contains("connection reset") { return "连接被关闭" }
        if cause.contains("timeout") || cause.contains("timed out") || cause.contains("deadline exceeded") { return "超时" }
        if cause.contains("refused") { return "被拒绝" }
        if cause.contains("no such host") { return "域名解析失败" }
        return "失败"
    }

    static func logMessage(_ message: String, timeZone: TimeZone? = nil) -> String {
        let marker = "expire at "
        guard message.contains(marker) else { return message }
        let parts = message.components(separatedBy: marker)
        var local = localLogTime
        if let timeZone { local.timeZone = timeZone }
        return parts.dropFirst().reduce(into: parts[0]) { text, part in
            let timestamp = String(part.prefix(19))
            text += marker
            if let date = try? utcLogTime.parse(timestamp), utcLogTime.format(date) == timestamp {
                text += local.format(date) + part.dropFirst(19)
            } else {
                text += part
            }
        }
    }
}

enum RuntimeLogFilter: String, CaseIterable {
    case infoAndAbove = "信息及以上"
    case all = "全部"
    case debug = "调试"
    case info = "信息"
    case warning = "警告"
    case error = "错误"

    func includes(_ raw: String) -> Bool {
        let level = raw.lowercased()
        switch self {
        case .all: return true
        case .infoAndAbove: return ["info", "warning", "warn", "error", "fatal"].contains(level)
        case .debug: return level == "debug"
        case .info: return level == "info"
        case .warning: return level == "warning" || level == "warn"
        case .error: return level == "error" || level == "fatal"
        }
    }
}
