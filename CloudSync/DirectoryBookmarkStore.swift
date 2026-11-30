import CryptoKit
import Foundation

public enum DirectoryBookmarkError: Error, LocalizedError {
    case missing
    case permissionDenied
    case invalid

    public var errorDescription: String? {
        switch self {
        case .missing: return "Choose a sync folder."
        case .permissionDenied: return "The sync folder permission was revoked. Choose the folder again."
        case .invalid: return "The saved folder authorization cannot be restored. Choose the folder again."
        }
    }
}

public final class ScopedDirectoryAccess: Sendable {
    public let url: URL

    fileprivate let binding: String
    public let syncFolderID: String

    public convenience init(url: URL) throws {
        try self.init(url: url, binding: UUID().uuidString)
    }

    fileprivate init(url: URL, binding: String) throws {
        guard url.startAccessingSecurityScopedResource() else { throw DirectoryBookmarkError.permissionDenied }
        do { try CoordinatedYAMLFiles.checkDirectory(url) }
        catch {
            url.stopAccessingSecurityScopedResource()
            throw error
        }
        self.url = url
        self.binding = binding
        syncFolderID = SHA256.hash(data: Data(binding.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    deinit { url.stopAccessingSecurityScopedResource() }
}

public struct DirectoryBookmarkStore: Sendable {
    private let bookmarkURL: URL

    public init(bookmarkURL: URL) { self.bookmarkURL = bookmarkURL }

    // Keep the identity and authorization in one atomic write when the user changes folders.
    private struct Record: Codable {
        let binding: String
        let bookmark: Data
    }

    @discardableResult
    public func save(_ url: URL, replacing previous: ScopedDirectoryAccess? = nil) throws -> ScopedDirectoryAccess {
        let binding = previous?.url.standardizedFileURL == url.standardizedFileURL ? previous?.binding : nil
        let access = try ScopedDirectoryAccess(url: url, binding: binding ?? UUID().uuidString)
        try persist(access, bookmark: createBookmark(url))
        return access
    }

    private func createBookmark(_ url: URL) throws -> Data {
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkCreationOptions = [.minimalBookmark]
        #endif
        return try url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    private func persist(_ access: ScopedDirectoryAccess, bookmark: Data) throws {
        let record = Record(binding: access.binding, bookmark: bookmark)
        try CoordinatedYAMLFiles.createDirectory(bookmarkURL.deletingLastPathComponent())
        try CoordinatedYAMLFiles.atomicWrite(PropertyListEncoder().encode(record), to: bookmarkURL)
    }

    public func restore() throws -> URL {
        try restoreAccess().url
    }

    public func restoreAccess() throws -> ScopedDirectoryAccess {
        guard let stored = try CoordinatedYAMLFiles.readBytes(bookmarkURL) else { throw DirectoryBookmarkError.missing }
        let record = try? PropertyListDecoder().decode(Record.self, from: stored)
        let data = record?.bookmark ?? stored
        var stale = false
        var options: URL.BookmarkResolutionOptions = [.withoutUI]
        #if os(macOS)
        options.insert(.withSecurityScope)
        #endif
        let url: URL
        do {
            url = try URL(resolvingBookmarkData: data, options: options, relativeTo: nil, bookmarkDataIsStale: &stale)
        } catch { throw DirectoryBookmarkError.invalid }
        let binding = record?.binding ?? legacyBinding(bookmark: data, url: url)
        let access = try ScopedDirectoryAccess(url: url, binding: binding)
        if stale {
            try? persist(access, bookmark: createBookmark(url))
        } else if record == nil {
            try? persist(access, bookmark: data)
        }
        return access
    }

    private func legacyBinding(bookmark: Data, url: URL) -> String {
        // The old state directory and auto-sync preference used the original URL's hash.
        guard var path = NSURL.resourceValues(forKeys: [.pathKey], fromBookmarkData: bookmark)?[.pathKey] as? String
        else { return url.standardizedFileURL.absoluteString }
        if path.hasPrefix("/private/var/"), url.standardizedFileURL.path.hasPrefix("/var/") {
            path.removeFirst("/private".count)
        }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.absoluteString
    }

    public func clear() throws {
        do { try FileManager.default.removeItem(at: bookmarkURL) }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { return }
    }
}
