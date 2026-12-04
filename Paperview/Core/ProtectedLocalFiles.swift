import Foundation

/// Pending edits and snapshots both contain private content. Keep atomic replacements inside an
/// excluded directory and apply complete file protection to the replacement itself.
enum ProtectedLocalFiles {
    // Existing edit journals may contain many complete PencilKit archives. Library/download
    // quotas must never make an already valid journal unreadable; `read` requests count + 1.
    static let journalLimit = Int.max - 1
    private static let manager = FileManager.default

    private static func excludeFromBackup(_ url: URL) throws {
        var location = url, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try location.setResourceValues(values)
    }

    private static func directory(_ url: URL) throws {
        try manager.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try excludeFromBackup(url)
    }

    static func size(_ url: URL, limit: Int) throws -> Int {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false, let size = values.fileSize, size >= 0 else { throw PaperError.invalidResponse }
        guard size <= limit else { throw PaperError.oversized }
        return size
    }

    static func read(_ url: URL, limit: Int) throws -> Data {
        let count = try size(url, limit: limit)
        // Harden pre-offline journals in place without rewriting or deleting their contents.
        try excludeFromBackup(url.deletingLastPathComponent())
        try manager.setAttributes([.protectionKey: FileProtectionType.complete, .posixPermissions: 0o600], ofItemAtPath: url.path)
        try excludeFromBackup(url)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: count + 1) ?? Data()
        guard data.count == count else { throw PaperError.invalidResponse }
        return data
    }

    static func write(_ data: Data, to url: URL, limit: Int) throws {
        guard data.count <= limit else { throw PaperError.oversized }
        try directory(url.deletingLastPathComponent())
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        // The parent exclusion already covers the new file, even if setting it directly fails.
        try? excludeFromBackup(url)
    }
}
