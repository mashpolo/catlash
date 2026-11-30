import Foundation
import Network

public struct ExitIP: Codable, Equatable, Sendable {
    public let ip: String
    public let countryCode: String?
    public let organization: String?
    public let networkType: String
    public let quality: String
    public let qualityExplanation: String
    public let qualityDetails: IPQuality?
    public let failures: [IPQualityFailure]
    public let checkedAt: Date?
    public let cached: Bool
    public var addressFamily: String { Self.isIPv4(ip) ? "IPv4" : "IPv6" }

    func localizedRegion(in locale: Locale = .current) -> String? {
        guard let countryCode else { return nil }
        guard let name = locale.localizedString(forRegionCode: countryCode), name != countryCode else { return countryCode }
        return "\(name)（\(countryCode)）"
    }

    public static func decodeQuality(_ data: Data) throws -> ExitIP {
        guard data.count <= 65_536 else { throw ExitIPError.invalidResponse }
        let response = try JSONDecoder().decode(QualityResponse.self, from: data)
        guard isIPv4(response.ip) || isNativeIPv6(response.ip) else { throw ExitIPError.invalidResponse }
        let details = response.quality
        return ExitIP(
            ip: response.ip,
            countryCode: countryCode(response.countryCode),
            organization: text(details?.organization, maximumBytes: 512) ?? text(response.organization, maximumBytes: 512),
            networkType: details?.type.label ?? "未分类",
            quality: details?.level.label ?? "未知",
            qualityExplanation: details?.explanation ?? "已取得出口 IP；各来源暂未提供可用的分类信息，质量未知。",
            qualityDetails: details,
            failures: response.failures ?? [],
            checkedAt: response.checkedAt.map(Date.init(timeIntervalSince1970:)),
            cached: response.cached
        )
    }

    private static func isIPv4(_ ip: String) -> Bool {
        ip.utf8.count <= 15 && ip.split(separator: ".", omittingEmptySubsequences: false).count == 4 &&
            ip.utf8.allSatisfy({ $0 == 46 || (48...57).contains($0) }) && IPv4Address(ip) != nil
    }

    private static func isNativeIPv6(_ ip: String) -> Bool {
        guard ip.utf8.count <= 45, !ip.contains("%"), let address = IPv6Address(ip) else { return false }
        let prefix = address.rawValue.prefix(12)
        return prefix != Data(repeating: 0, count: 10) + Data([0xff, 0xff])
    }

    private static func countryCode(_ value: String?) -> String? {
        guard let code = text(value, maximumBytes: 2)?.uppercased(), code.utf8.count == 2,
              code.utf8.allSatisfy({ (65...90).contains($0) }) else { return nil }
        return code
    }

    private static func text(_ value: String?, maximumBytes: Int) -> String? {
        guard let value, value.utf8.count <= maximumBytes else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

private struct QualityResponse: Decodable {
    let ip: String
    let countryCode: String?
    let organization: String?
    let quality: IPQuality?
    let failures: [IPQualityFailure]?
    let checkedAt: TimeInterval?
    let cached: Bool
}

private enum ExitIPError: LocalizedError {
    case invalidResponse
    var errorDescription: String? { "出口 IP 服务返回了无效数据。" }
}
