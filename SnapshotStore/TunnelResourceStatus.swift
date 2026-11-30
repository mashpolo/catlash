import Foundation

public struct TunnelResourceStatus: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable {
        case preparing
        case applying
        case failed
        case ready
    }

    public let phase: Phase
    public let operationID: UUID?
    public let message: String

    public init(phase: Phase, message: String, operationID: UUID? = nil) {
        self.operationID = operationID
        self.phase = phase
        self.message = message
    }
}

/// State owned by the provider's serial queue. Each new intent supersedes its predecessor.
struct TunnelRevisionIntent {
    private(set) var generation: UInt64 = 0
    var resources: TunnelResourceStatus?
    private var revisionChain: Set<String> = []

    mutating func begin(revision: String? = nil, applyingResources: Bool = false) -> (generation: UInt64, keepsSharing: Bool) {
        let keepsSharing = applyingResources || revision.map(revisionChain.contains) == true
        if !keepsSharing { revisionChain.removeAll() }
        if let revision { revisionChain.insert(revision) }
        generation &+= 1
        resources = applyingResources ? .init(phase: .applying, message: "资源已下载，正在自动应用完整配置。") : nil
        return (generation, keepsSharing)
    }

    mutating func didApply(revision: String, active: String?, error: Error?) {
        guard let active else { revisionChain.removeAll(); return }
        if error == nil {
            // Startup preparation can produce an active revision different from the request.
            revisionChain.formUnion([revision, active])
        } else if !revisionChain.contains(active) {
            // The requested chain failed and the previous revision is running again.
            revisionChain = [active]
        }
    }

    mutating func finishResources(for owner: UInt64, error: Error?) {
        guard owner == generation else { return }
        resources = error == nil
            ? .init(phase: .ready, message: "配置资源已就绪。")
            : .init(phase: .failed, message: "完整配置应用失败，请查看连接状态后重试。")
    }
}
