import CryptoKit
import Foundation

public struct ProfileLinkedResource: Codable, Equatable, Identifiable, Sendable {
    public let path: String
    public let displayName: String
    public let sha256: String
    public let size: Int
    public var id: String { path }
}

public actor ProfileResourceLinks {
    private let root: URL
    public init(root: URL) { self.root = root }

    public func associate(profileID: String, path: String, displayName: String, data: Data) throws -> ProfileLinkedResource {
        guard !path.isEmpty, !displayName.isEmpty else { throw ProfileResourceLinkError.invalidAssociation }
        guard data.count <= ResourceBundleStore.maximumResourceBytes else { throw ResourceBundleError.resourceTooLarge }
        let link = ProfileLinkedResource(path: path, displayName: displayName, sha256: digest(data), size: data.count)
        return try withManifest(profileID: profileID) { manifest in
            manifest.links[path] = link
            try validate(manifest)
            let directory = root.appendingPathComponent("data", isDirectory: true)
            if try !StorageUsage.hasDirectory(directory) {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            }
            try write(data, to: directory.appendingPathComponent(link.sha256))
            return link
        }
    }

    public func list(profileID: String) throws -> [ProfileLinkedResource] {
        try withManifest(profileID: profileID) { $0.links.values.sorted { $0.path < $1.path } }
    }

    public func hasLocalResourceHistory(profileID: String) throws -> Bool {
        try withManifest(profileID: profileID) { !$0.links.isEmpty }
    }

    public func localFiles(profileID: String) throws -> [String: Data] {
        try withManifest(profileID: profileID) { manifest in
            guard !manifest.links.isEmpty else { return [:] }
            guard try StorageUsage.hasDirectory(root.appendingPathComponent("data")) else { throw ProfileResourceLinkError.corruptStorage }
            var files: [String: Data] = [:]
            for link in manifest.links.values {
                let url = root.appendingPathComponent("data").appendingPathComponent(link.sha256)
                let data = try read(url, maximum: link.size)
                guard data.count == link.size, digest(data) == link.sha256 else { throw ProfileResourceLinkError.corruptStorage }
                files[link.path] = data
            }
            return files
        }
    }

    public func remove(profileID: String, path: String) throws {
        try withDirectory {
            try modify(profileID: profileID) { _ = $0.links.removeValue(forKey: path) }
            _ = try pruneData()
        }
    }

    public func copy(from source: String, to destination: String) throws {
        try withDirectory {
            let links = try modify(profileID: source) { $0.links }
            try modify(profileID: destination) { $0.links = links }
        }
    }

    public func delete(profileID: String) throws {
        try withDirectory {
            try modify(profileID: profileID) { $0.links.removeAll() }
            let marker = legacyMarker(profileID: profileID)
            if try StorageUsage.hasDirectory(marker.deletingLastPathComponent()), FileManager.default.fileExists(atPath: marker.path) {
                try FileManager.default.removeItem(at: marker)
            }
            _ = try pruneData()
        }
    }

    // Older versions kept an empty manifest to block reuse of revoked local resources.
    public func legacyInvalidationDate(profileID: String) throws -> Date? {
        try withDirectory {
            try modify(profileID: profileID) { _ in }
            let marker = legacyMarker(profileID: profileID)
            guard try StorageUsage.hasDirectory(marker.deletingLastPathComponent()),
                  FileManager.default.fileExists(atPath: marker.path) else { return nil }
            let values = try marker.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true, let date = values.contentModificationDate else {
                throw ProfileResourceLinkError.corruptStorage
            }
            return date
        }
    }

    private func legacyMarker(profileID: String) -> URL {
        root.appendingPathComponent("legacy-invalidations").appendingPathComponent(digest(Data(profileID.utf8)))
    }

    private func migrateLegacyManifest(_ manifest: Manifest) throws {
        guard manifest.links.isEmpty else { return }
        let marker = legacyMarker(profileID: manifest.profileID)
        let directory = marker.deletingLastPathComponent()
        if try !StorageUsage.hasDirectory(directory) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        if !FileManager.default.fileExists(atPath: marker.path) { try write(Data(), to: marker) }
    }

    public func pruneUnused() throws -> Int64 {
        try withDirectory { try pruneData() }
    }

    public func unusedBytes() throws -> Int64 {
        guard try StorageUsage.hasDirectory(root) else { return 0 }
        return try withDirectory { try unusedFiles().reduce(0) { try $0 + StorageUsage.bytes(at: $1) } }
    }

    private func pruneData() throws -> Int64 {
        let stale = try unusedFiles { try migrateLegacyManifest($0) }
        return try stale.reduce(0) { try $0 + StorageUsage.remove($1) }
    }

    private func unusedFiles(handleLegacy: (Manifest) throws -> Void = { _ in }) throws -> [URL] {
        let directory = root.appendingPathComponent("data")
        let files = try StorageUsage.contents(of: directory)
        var kept = Set<String>()
        var stale = [URL]()
        for file in try StorageUsage.contents(of: root) where file.pathExtension == "json" {
            let manifest = try readManifest(file)
            if manifest.links.isEmpty {
                try handleLegacy(manifest)
                stale.append(file)
            }
            kept.formUnion(manifest.links.values.map(\.sha256))
        }
        stale += files.filter { isDigest($0.lastPathComponent) && !kept.contains($0.lastPathComponent) }
        return stale
    }

    private struct Manifest: Codable, Equatable {
        var version = 1
        let profileID: String
        var links: [String: ProfileLinkedResource] = [:]
    }

    private func withManifest<T>(profileID: String, operation: (inout Manifest) throws -> T) throws -> T {
        try withDirectory { try modify(profileID: profileID, operation: operation) }
    }

    // Manifest writes and blob collection share a directory-wide transaction across store instances.
    private func withDirectory<T>(_ operation: () throws -> T) throws -> T {
        try coordinate(root) { location in
            if try !StorageUsage.hasDirectory(location) {
                try FileManager.default.createDirectory(at: location, withIntermediateDirectories: true)
            }
            return try operation()
        }
    }

    private func modify<T>(profileID: String, operation: (inout Manifest) throws -> T) throws -> T {
        guard !profileID.isEmpty else { throw ProfileResourceLinkError.invalidAssociation }
        let url = manifestURL(profileID: profileID)
        let exists = FileManager.default.fileExists(atPath: url.path)
        var manifest = exists ? try readManifest(url) : Manifest(profileID: profileID)
        if exists { try migrateLegacyManifest(manifest) }
        let before = manifest
        let result = try operation(&manifest)
        if manifest.links.isEmpty, exists {
            try FileManager.default.removeItem(at: url)
        } else if manifest != before {
            let data = try JSONEncoder().encode(manifest)
            guard data.count <= ResourceBundleStore.maximumResourceBytes else { throw ResourceBundleError.bundleTooLarge }
            try write(data, to: url)
        }
        return result
    }

    private func readManifest(_ url: URL) throws -> Manifest {
        let data = try read(url, maximum: ResourceBundleStore.maximumResourceBytes)
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              manifestURL(profileID: manifest.profileID).lastPathComponent == url.lastPathComponent else {
            throw ProfileResourceLinkError.corruptStorage
        }
        try validate(manifest)
        return manifest
    }

    private func manifestURL(profileID: String) -> URL {
        root.appendingPathComponent(digest(Data(profileID.utf8)) + ".json")
    }

    private func validate(_ manifest: Manifest) throws {
        guard manifest.version == 1 else { throw ProfileResourceLinkError.corruptStorage }
        var total = 0
        for (path, link) in manifest.links {
            guard !path.isEmpty, link.path == path, !link.displayName.isEmpty,
                  isDigest(link.sha256),
                  (0...ResourceBundleStore.maximumResourceBytes).contains(link.size) else {
                throw ProfileResourceLinkError.corruptStorage
            }
            total += link.size
            guard total <= ResourceBundleStore.maximumBundleBytes else { throw ResourceBundleError.bundleTooLarge }
        }
    }

    private func read(_ url: URL, maximum: Int) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size <= maximum else { throw ProfileResourceLinkError.corruptStorage }
        let data = try Data(contentsOf: url)
        guard data.count <= maximum else { throw ProfileResourceLinkError.corruptStorage }
        return data
    }

    private func write(_ data: Data, to url: URL) throws {
        var options: Data.WritingOptions = .atomic
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try data.write(to: url, options: options)
    }

    private func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private func coordinate<T>(_ url: URL, operation: (URL) throws -> T) throws -> T {
        var result: Result<T, Error>?
        var error: NSError?
        let accessor: (URL) -> Void = { location in result = Result { try operation(location) } }
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &error, byAccessor: accessor)
        do {
            if let error { throw error }
            guard let result else { throw ProfileResourceLinkError.storageFailure }
            return try result.get()
        } catch let error as ProfileResourceLinkError { throw error }
        catch let error as ResourceBundleError { throw error }
        catch { throw ProfileResourceLinkError.storageFailure }
    }
}

public enum ProfileResourceLinkError: Error, Equatable, LocalizedError {
    case invalidAssociation, corruptStorage, storageFailure
    public var errorDescription: String? {
        switch self {
        case .invalidAssociation: "资源关联信息无效。"
        case .corruptStorage: "本地资源副本缺失或已损坏，请重新选择文件。"
        case .storageFailure: "本地资源无法保存或读取。"
        }
    }
}
