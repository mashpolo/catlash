import Foundation

public struct ProxySharingConfiguration: Codable, Sendable {
    public var enabled: Bool
    public var listenAddress: String
    public var httpPort: Int
    public var socksPort: Int
    public var username: String
    public var password: String

    public init(enabled: Bool, listenAddress: String = "0.0.0.0", httpPort: Int = 7890, socksPort: Int = 7891,
                username: String = "", password: String = "") {
        self.enabled = enabled
        self.listenAddress = listenAddress
        self.httpPort = httpPort
        self.socksPort = socksPort
        self.username = username
        self.password = password
    }
}

public struct ProxySharingStatus: Codable, Sendable {
    public let enabled: Bool
    public let listenAddress: String
    public let httpPort: Int
    public let socksPort: Int
}

/// In-memory settings owned by the extension's serial control queue.
struct SessionSharingSettings {
    private var configuration: ProxySharingConfiguration?

    mutating func record(_ requested: ProxySharingConfiguration, status: ProxySharingStatus) {
        configuration = status.enabled ? requested : nil
    }

    mutating func restore(using apply: (ProxySharingConfiguration) throws -> ProxySharingStatus) throws {
        guard let saved = configuration else { return }
        configuration = nil
        let status = try apply(saved)
        record(saved, status: status)
    }
}

struct SharingEndpointFields {
    private typealias Values = (String, String, String)
    private var lastSynchronized: Values?
    private var values: Values { (listenAddress, httpPort, socksPort) }
    var listenAddress: String
    var httpPort = "7890"
    var socksPort = "7891"

    init(wifiIPv4: String?) {
        listenAddress = wifiIPv4 ?? "0.0.0.0"
    }

    mutating func refresh(from status: ProxySharingStatus?, replacing submitted: Self? = nil) {
        guard let status, status.enabled else { return }
        let previous = submitted?.values ?? lastSynchronized
        let updated = (status.listenAddress, String(status.httpPort), String(status.socksPort))
        lastSynchronized = updated
        if let previous, values != previous { return }
        (listenAddress, httpPort, socksPort) = updated
    }
}
