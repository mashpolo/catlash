import CryptoKit
import Darwin
import Foundation

public struct SnapshotStore: Sendable {
    public struct PreparedSnapshot: Sendable {
        public let revision: String
        fileprivate let rootPath: String
        fileprivate let lease: PreparationLease
        fileprivate init(revision: String, rootPath: String, lease: PreparationLease) {
            self.lease = lease
            self.revision = revision
            self.rootPath = rootPath
        }
    }

    public struct ResourceAdoption: Sendable {
        fileprivate let source: String
        fileprivate let prepared: PreparedSnapshot
    }

    static var sharedContainerURL: URL? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "FlClashAppGroup") as? String else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
    }

    private let root: URL

    public init(root: URL) { self.root = root }

    // A shared directory lock spans publication of a bundle, its snapshot and the receipt.
    // Separate descriptors also serialize collection against writers in the other process.
    public final class PreparationLease: Sendable {
        private let descriptor: Int32

        fileprivate init(root: URL, exclusive: Bool) throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw SnapshotStoreError.storageFailure }
            guard flock(descriptor, exclusive ? LOCK_EX | LOCK_NB : LOCK_SH) == 0 else {
                close(descriptor)
                throw MaintenanceError.busy
            }
            self.descriptor = descriptor
        }
        deinit { close(descriptor) }
    }

    private enum MaintenanceError: LocalizedError {
        case busy
        var errorDescription: String? { "正在准备配置或更新资源，请稍后再清理。" }
    }

    public func holdPreparation() throws -> PreparationLease {
        try PreparationLease(root: root, exclusive: false)
    }

    private struct Diagnostic: Codable {
        let session: UUID
        let configuration: RuntimeConfiguration
    }

    public func prepareDiagnostic(configuration: RuntimeConfiguration) throws -> String {
        try configuration.validate()
        switch configuration.outbound {
        case .direct: break
        case let .socks5(_, _, _, password, _) where password.isEmpty: break
        default: throw SnapshotStoreError.invalidConfiguration
        }
        let lease = try holdPreparation()
        defer { withExtendedLifetime(lease) {} }
        let directory = root.appendingPathComponent("diagnostics")
        if try !StorageUsage.hasDirectory(directory) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        let data = try JSONEncoder().encode(Diagnostic(session: UUID(), configuration: configuration))
        let revision = digest(data)
        try write(data, to: diagnosticURL(revision))
        return revision
    }

    private func diagnosticURL(_ revision: String) -> URL {
        root.appendingPathComponent("diagnostics").appendingPathComponent(revision + ".json")
    }

    public func isDiagnostic(revision: String) throws -> Bool {
        try validateRevision(revision)
        let url = diagnosticURL(revision)
        guard try StorageUsage.hasDirectory(url.deletingLastPathComponent()) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    public func removeDiagnostic(revision: String) throws {
        try validateRevision(revision)
        guard !FileManager.default.fileExists(atPath: snapshotURL(revision).path) else { throw SnapshotStoreError.invalidRevision }
        let url = diagnosticURL(revision)
        guard try StorageUsage.hasDirectory(url.deletingLastPathComponent()) else { return }
        do { try FileManager.default.removeItem(at: url) }
        catch let error as CocoaError where [.fileReadNoSuchFile, .fileNoSuchFile].contains(error.code) {
            // The app and extension may finish cleaning the same session concurrently.
        }
    }

    public func prepare(configuration: RuntimeConfiguration) throws -> PreparedSnapshot {
        try configuration.validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try prepare(data: encoder.encode(configuration))
    }

    public func prepare(data: Data) throws -> PreparedSnapshot {
        _ = try RuntimeConfiguration.decode(data)
        let lease = try holdPreparation()
        let revision = digest(data)
        let directory = root.appendingPathComponent("snapshots", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw SnapshotStoreError.storageFailure
        }
        let destination = snapshotURL(revision)
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try load(revision: revision)
        } else {
            try write(data, to: destination)
        }
        return PreparedSnapshot(revision: revision, rootPath: root.standardizedFileURL.path, lease: lease)
    }

    @discardableResult
    public func commit(_ prepared: PreparedSnapshot) throws -> String {
        guard prepared.rootPath == root.standardizedFileURL.path else { throw SnapshotStoreError.invalidRevision }
        defer { withExtendedLifetime(prepared.lease) {} }
        try writeReference(prepared.revision, name: "pending")
        return prepared.revision
    }

    public func load(revision: String) throws -> Data {
        try readSnapshot(revision: revision).data
    }

    public func loadForActivation(revision: String) throws -> Data {
        let snapshot = try readSnapshot(revision: revision)
        if let resources = snapshot.configuration.resources {
            _ = try ResourceBundleStore(root: root.appendingPathComponent("Resources", isDirectory: true)).directory(id: resources)
        }
        return snapshot.data
    }

    private func readSnapshot(revision: String) throws -> (data: Data, configuration: RuntimeConfiguration) {
        try validateRevision(revision)
        if let data = try read(snapshotURL(revision), maximumSize: RuntimeConfiguration.maximumSize) {
            guard digest(data) == revision else { throw SnapshotStoreError.corruptSnapshot }
            return (data, try RuntimeConfiguration.decode(data))
        }
        guard let data = try read(diagnosticURL(revision), maximumSize: 32 * 1024) else {
            throw SnapshotStoreError.missingSnapshot
        }
        guard digest(data) == revision else { throw SnapshotStoreError.corruptSnapshot }
        let configuration = try JSONDecoder().decode(Diagnostic.self, from: data).configuration
        return (try JSONEncoder().encode(configuration), configuration)
    }

    public func recordResourcePreparation(source: String, prepared: String) throws {
        let original = try RuntimeConfiguration.decode(loadForActivation(revision: source))
        let final = try RuntimeConfiguration.decode(loadForActivation(revision: prepared))
        guard case .mihomo = original.outbound, original.allowDeferredResources || !final.allowDeferredResources,
              RuntimeConfiguration(version: original.version, mtu: original.mtu, outbound: original.outbound,
                                   resources: final.resources, profileID: original.profileID,
                                   allowDeferredResources: final.allowDeferredResources) == final else {
            throw SnapshotStoreError.invalidConfiguration
        }
        let directory = root.appendingPathComponent("resource-preparations", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try write(Data([1]), to: directory.appendingPathComponent(source + "-" + prepared))
    }

    public func prepareSuccessfulResourceAdoption() throws -> ResourceAdoption? {
        guard let source = try pendingRevision(), let final = try lastSuccessfulRevision(), source != final else { return nil }
        let receipt = root.appendingPathComponent("resource-preparations").appendingPathComponent(source + "-" + final)
        guard try read(receipt, maximumSize: 1) == Data([1]) else { return nil }
        let data = try loadForActivation(revision: final)
        let original = try RuntimeConfiguration.decode(loadForActivation(revision: source))
        let completed = try RuntimeConfiguration.decode(data)
        guard original.allowDeferredResources || !completed.allowDeferredResources,
              RuntimeConfiguration(version: original.version, mtu: original.mtu, outbound: original.outbound,
                                   resources: completed.resources, profileID: original.profileID,
                                   allowDeferredResources: completed.allowDeferredResources) == completed else { return nil }
        return ResourceAdoption(source: source, prepared: try prepare(data: data))
    }

    fileprivate func adopt(_ proposal: ResourceAdoption) throws -> Bool {
        guard try read(root.appendingPathComponent("pending"), maximumSize: 64) == Data(proposal.source.utf8),
              try read(root.appendingPathComponent("last-successful"), maximumSize: 64) == Data(proposal.prepared.revision.utf8) else { return false }
        try commit(proposal.prepared)
        return true
    }

    public func pendingRevision() throws -> String? {
        try readReference(name: "pending")
    }

    public func lastSuccessfulRevision() throws -> String? {
        try readReference(name: "last-successful")
    }

    public func lastSuccessfulRevision(profileID: String, yaml: Data) throws -> String? {
        let indexed = try readReference(name: profileSuccessReference(profileID: profileID, yaml: yaml))
        guard let revision = try indexed ?? lastSuccessfulRevision() else { return nil }
        let configuration = try readSnapshot(revision: revision).configuration
        guard configuration.profileID == profileID,
              case let .mihomo(source, _) = configuration.outbound,
              source.utf8.elementsEqual(yaml) else { return nil }
        return revision
    }

    public func markSuccessful(revision: String) throws {
        let lease = try holdPreparation()
        defer { withExtendedLifetime(lease) {} }
        if try isDiagnostic(revision: revision) { return }
        let configuration = try RuntimeConfiguration.decode(loadForActivation(revision: revision))
        try writeReference(revision, name: "last-successful")
        // This index is only a cache hint. A failed cache write must not turn an
        // already successful activation into a failed lifecycle transition.
        if configuration.resources != nil, let profileID = configuration.profileID,
           case let .mihomo(yaml, _) = configuration.outbound {
            try? recordProfileSuccess(revision: revision, profileID: profileID, yaml: Data(yaml.utf8))
        }
    }

    private func recordProfileSuccess(revision: String, profileID: String, yaml: Data) throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("profile-successes"), withIntermediateDirectories: true)
        try writeReference(revision, name: profileSuccessReference(profileID: profileID, yaml: yaml))
    }

    private func profileSuccessReference(profileID: String, yaml: Data) -> String {
        "profile-successes/" + digest(Data(profileID.utf8)) + "-" + digest(yaml)
    }

    public func removeProfileSuccesses(profileID: String) throws {
        let lease = try holdPreparation()
        defer { withExtendedLifetime(lease) {} }
        let prefix = digest(Data(profileID.utf8)) + "-"
        for file in try StorageUsage.contents(of: root.appendingPathComponent("profile-successes"))
            where file.lastPathComponent.hasPrefix(prefix) {
            try FileManager.default.removeItem(at: file)
        }
    }

    public func removeCoreState(profileID: String) throws {
        try CoreStateStore.validateProfileID(profileID)
        let directory = root.deletingLastPathComponent().appendingPathComponent("CoreState")
        guard try StorageUsage.hasDirectory(directory) else { return }
        let profile = directory.appendingPathComponent(CoreStateStore.identifier(profileID: profileID))
        if try StorageUsage.hasDirectory(profile) { try FileManager.default.removeItem(at: profile) }
    }

    public func pruneCoreState(keepingProfileIDs: Set<String>) throws -> Int64 {
        try unusedCoreState(keepingProfileIDs: keepingProfileIDs).reduce(0) { try $0 + StorageUsage.remove($1) }
    }

    private func unusedCoreState(keepingProfileIDs: Set<String>) throws -> [URL] {
        let kept = Set(keepingProfileIDs.map(CoreStateStore.identifier(profileID:)))
        let directory = root.deletingLastPathComponent().appendingPathComponent("CoreState")
        return try StorageUsage.contents(of: directory)
            .filter { isRevision($0.lastPathComponent) && !kept.contains($0.lastPathComponent) }
    }

    public func pruneUnused(keeping extraRevisions: Set<String> = []) throws -> Int64 {
        try pruneUnused(keeping: extraRevisions, keepingCoreStateFor: nil)
    }

    public func pruneUnused(keeping extraRevisions: Set<String>, keepingCoreStateFor profileIDs: Set<String>?) throws -> Int64 {
        try processUnused(keeping: extraRevisions, keepingCoreStateFor: profileIDs, operation: StorageUsage.remove)
    }

    public func unusedBytes(keeping extraRevisions: Set<String>, keepingCoreStateFor profileIDs: Set<String>?) throws -> Int64 {
        try processUnused(keeping: extraRevisions, keepingCoreStateFor: profileIDs, operation: StorageUsage.bytes(at:))
    }

    private func processUnused(keeping extraRevisions: Set<String>, keepingCoreStateFor profileIDs: Set<String>?,
                               operation: (URL) throws -> Int64) throws -> Int64 {
        let lock = try PreparationLease(root: root, exclusive: true)
        defer { withExtendedLifetime(lock) {} }
        var kept = extraRevisions
        if let pending = try pendingRevision() { kept.insert(pending) }
        let possibleStarts = kept
        if let successful = try lastSuccessfulRevision() { kept.insert(successful) }
        for file in try StorageUsage.contents(of: root.appendingPathComponent("profile-successes")) {
            if let revision = try readReference(name: "profile-successes/" + file.lastPathComponent) { kept.insert(revision) }
        }

        var stale = try unusedReceipts(keeping: &kept)
        var bundles = Set<String>()
        var keptProfiles = profileIDs
        for revision in kept {
            let configuration = try readSnapshot(revision: revision).configuration
            if let bundle = configuration.resources { bundles.insert(bundle) }
            if possibleStarts.contains(revision), let id = configuration.profileID { keptProfiles?.insert(id) }
        }

        // Finish reading every root and validating directory boundaries before the first deletion.
        for name in ["snapshots", "diagnostics"] {
            let files = try StorageUsage.contents(of: root.appendingPathComponent(name))
            stale += files.filter {
                let revision = $0.deletingPathExtension().lastPathComponent
                return $0.pathExtension == "json" && isRevision(revision) && !kept.contains(revision)
            }
        }
        let resources = root.appendingPathComponent("Resources")
        if try StorageUsage.hasDirectory(resources) {
            stale += try StorageUsage.contents(of: resources.appendingPathComponent("bundles")).filter {
                isRevision($0.lastPathComponent) && !bundles.contains($0.lastPathComponent)
            }
        }
        stale += try StorageUsage.contents(of: root.appendingPathComponent("DownloaderCache"))
        if let keptProfiles { stale += try unusedCoreState(keepingProfileIDs: keptProfiles) }
        return try stale.reduce(0) { try $0 + operation($1) }
    }

    private func unusedReceipts(keeping kept: inout Set<String>) throws -> [URL] {
        let receipts = try StorageUsage.contents(of: root.appendingPathComponent("resource-preparations"))
        var neighbors: [String: Set<String>] = [:]
        var endpoints: [URL: String] = [:]
        for receipt in receipts {
            let pair = receipt.lastPathComponent.components(separatedBy: "-")
            guard pair.count == 2, pair.allSatisfy(isRevision),
                  try read(receipt, maximumSize: 1) == Data([1]) else { throw SnapshotStoreError.corruptSnapshot }
            neighbors[pair[0], default: []].insert(pair[1])
            neighbors[pair[1], default: []].insert(pair[0])
            endpoints[receipt] = pair[0]
        }
        var work = Array(kept)
        while let revision = work.popLast() {
            for neighbor in neighbors[revision] ?? [] where kept.insert(neighbor).inserted { work.append(neighbor) }
        }
        return endpoints.compactMap { kept.contains($0.value) ? nil : $0.key }
    }

    private func readReference(name: String) throws -> String? {
        guard let data = try read(root.appendingPathComponent(name), maximumSize: 64) else { return nil }
        guard let revision = String(data: data, encoding: .utf8) else { throw SnapshotStoreError.invalidRevision }
        _ = try load(revision: revision)
        return revision
    }

    private func writeReference(_ revision: String, name: String) throws {
        try write(Data(revision.utf8), to: root.appendingPathComponent(name))
    }

    private func snapshotURL(_ revision: String) -> URL {
        root.appendingPathComponent("snapshots", isDirectory: true).appendingPathComponent(revision + ".json")
    }

    private func validateRevision(_ revision: String) throws {
        guard isRevision(revision) else { throw SnapshotStoreError.invalidRevision }
    }

    private func isRevision(_ revision: String) -> Bool {
        revision.utf8.count == 64 && revision.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func read(_ url: URL, maximumSize: Int) throws -> Data? {
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, size <= maximumSize else {
                throw SnapshotStoreError.corruptSnapshot
            }
            let data = try Data(contentsOf: url)
            guard data.count <= maximumSize else { throw SnapshotStoreError.corruptSnapshot }
            return data
        } catch let error as SnapshotStoreError {
            throw error
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        } catch {
            throw SnapshotStoreError.storageFailure
        }
    }

    private func write(_ data: Data, to url: URL) throws {
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        do {
            try data.write(to: url, options: options)
        } catch {
            throw SnapshotStoreError.storageFailure
        }
    }
}

@MainActor
public final class SnapshotCommitCoordinator {
    public struct Intent: Sendable {
        fileprivate let id: UUID
        fileprivate init(id: UUID) { self.id = id }
    }

    private var current = UUID()
    private var preparing = false

    public init() {}

    public func begin() -> Intent {
        let id = UUID()
        current = id
        preparing = true
        return Intent(id: id)
    }

    public func isCurrent(_ intent: Intent) -> Bool { current == intent.id }
    public func observe() -> Intent { Intent(id: current) }
    public func finish(_ intent: Intent) { if isCurrent(intent) { preparing = false } }

    public func adopt(_ proposal: SnapshotStore.ResourceAdoption, to store: SnapshotStore, observation: Intent) throws -> Bool {
        guard !preparing, isCurrent(observation) else { return false }
        return try store.adopt(proposal)
    }

    @discardableResult
    public func commit(_ prepared: SnapshotStore.PreparedSnapshot, to store: SnapshotStore, intent: Intent) throws -> String {
        try Task.checkCancellation()
        guard isCurrent(intent) else { throw CancellationError() }
        let revision = try store.commit(prepared)
        preparing = false
        return revision
    }
}
