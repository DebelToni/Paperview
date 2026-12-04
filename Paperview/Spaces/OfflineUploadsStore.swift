import Foundation
import CryptoKit

enum OfflineUploadError: LocalizedError {
    case unavailable, accountDenied, destinationDenied, invalidPDF, tooLarge, full, damaged, settled
    var errorDescription: String? {
        switch self {
        case .unavailable: return "Offline upload access is unavailable. Reconnect to Space."
        case .accountDenied: return "Account access changed. Reconnect to Space."
        case .destinationDenied: return "Upload access to this space is no longer available."
        case .invalidPDF: return "Choose an original PDF file."
        case .tooLarge: return "PDFs must be at most 40 MB."
        case .full: return "The upload queue is full (10 PDFs or 120 MB on this device)."
        case .damaged: return "The local upload could not be read. It has been preserved."
        case .settled: return "This PDF is no longer in the upload queue."
        }
    }
}

struct OfflineUpload: Codable, Identifiable {
    enum Status: String, Codable {
        case pending, offline, unsupported, denied, failed, rejected, damaged, removedOnServer
        var text: String {
            switch self {
            case .pending: return "Pending"
            case .offline: return "Waiting for connection"
            case .unsupported: return "Waiting for server support or space access"
            case .denied: return "Access denied"
            case .failed: return "Upload failed · waiting to retry"
            case .rejected: return "Upload rejected · retry manually"
            case .damaged: return "Local PDF could not be read"
            case .removedOnServer: return "Uploaded, then removed from Space · local copy kept"
            }
        }
        var canRetry: Bool { self != .removedOnServer && self != .damaged }
        var automaticallyRetries: Bool { canRetry && self != .rejected }
    }
    let id: UUID
    let spaceID: String
    let filename: String
    let created: Date
    let byteCount: Int
    let digest: Data
    var status: Status = .pending
    var deniedAt: Date? = nil
}

/// The parent directory is private App Support, not a document provider. All
/// filesystem mutations are serialized on the main actor, including quota checks.
@MainActor struct OfflineUploadsStore {
    nonisolated static let maxPDFBytes = 40 * 1024 * 1024
    static let maxBytes = 120 * 1024 * 1024
    static let maxFiles = 10
    let directory: URL
    private let files = FileManager.default

    private func folder(_ identity: String) -> URL {
        let key = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(key, isDirectory: true)
    }
    private func children(_ dir: URL) throws -> [URL] {
        do { return try files.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) }
        catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) { return [] }
    }
    private func itemFolder(_ scope: URL, _ id: UUID) -> URL { scope.appendingPathComponent(id.uuidString, isDirectory: true) }
    private func original(_ item: URL) -> URL { item.appendingPathComponent("original.pdf") }
    private func manifest(_ item: URL) -> URL { item.appendingPathComponent("upload.json") }
    private func createProtected(_ path: URL) throws {
        try files.createDirectory(at: path, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete, .posixPermissions: 0o700])
    }
    private func save(_ item: OfflineUpload, to folder: URL) throws {
        try JSONEncoder().encode(item).write(to: manifest(folder), options: [.atomic, .completeFileProtection])
    }
    private func cleanInterruptedOperations(_ scope: URL) throws {
        for path in try children(scope) where [".stage-", ".done-"].contains(where: { prefix in
            path.lastPathComponent.hasPrefix(prefix) && UUID(uuidString: String(path.lastPathComponent.dropFirst(prefix.count))) != nil
        }) { try files.removeItem(at: path) }
    }
    func entries(identity: String) throws -> [OfflineUpload] {
        let scope = folder(identity)
        try cleanInterruptedOperations(scope)
        return try children(scope).compactMap { path -> OfflineUpload? in
            guard let id = UUID(uuidString: path.lastPathComponent) else { return nil }
            let item = try JSONDecoder().decode(OfflineUpload.self, from: Self.read(manifest(path), max: 4096))
            guard id == item.id, path.lastPathComponent == id.uuidString, SpaceAPI.validPathID(item.spaceID),
                  item.byteCount > 0, item.byteCount <= Self.maxPDFBytes, item.digest.count == 32 else { throw OfflineUploadError.damaged }
            return item
        }.sorted { ($0.created, $0.id.uuidString) < ($1.created, $1.id.uuidString) }
    }
    private func checkQuota(adding size: Int) throws {
        var count = 0, bytes = 0
        for dir in try children(directory) where dir.lastPathComponent.utf8.count == 64 && dir.lastPathComponent.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) {
            try cleanInterruptedOperations(dir)
            for item in try children(dir) where UUID(uuidString: item.lastPathComponent) != nil {
                count += 1
                let fileBytes = try original(item).resourceValues(forKeys: [.fileSizeKey]).fileSize
                guard let fileBytes, (1...Self.maxPDFBytes).contains(fileBytes) else { throw OfflineUploadError.damaged }
                bytes += fileBytes
                guard count < Self.maxFiles, bytes <= Self.maxBytes - size else { throw OfflineUploadError.full }
            }
        }
    }
    func stage(identity: String, spaceID: String, data: Data, filename: String) throws {
        guard SpaceAPI.validPathID(spaceID) else { throw PaperError.invalidURL }
        guard data.count <= Self.maxPDFBytes else { throw OfflineUploadError.tooLarge }
        guard data.starts(with: Data("%PDF-".utf8)) else { throw OfflineUploadError.invalidPDF }
        let rawName = String(decoding: filename.utf8.prefix(240), as: UTF8.self)
        let name = String(rawName.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        let entry = OfflineUpload(id: UUID(), spaceID: spaceID, filename: name.isEmpty ? "Document.pdf" : name, created: Date(), byteCount: data.count, digest: Data(SHA256.hash(data: data)))
        var root = directory
        try createProtected(root)
        var resource = URLResourceValues(); resource.isExcludedFromBackup = true
        try root.setResourceValues(resource)
        let scope = folder(identity)
        try createProtected(scope)
        try cleanInterruptedOperations(scope)
        try checkQuota(adding: data.count)
        let staging = scope.appendingPathComponent(".stage-" + entry.id.uuidString, isDirectory: true)
        try createProtected(staging)
        defer { try? files.removeItem(at: staging) }
        try data.write(to: original(staging), options: [.atomic, .completeFileProtection])
        try save(entry, to: staging)
        // One rename publishes the original and its permanent idempotency key.
        try files.moveItem(at: staging, to: itemFolder(scope, entry.id))
    }
    func update(_ entry: OfflineUpload, identity: String) throws {
        try save(entry, to: itemFolder(folder(identity), entry.id))
    }
    func remove(_ entry: OfflineUpload, identity: String) throws {
        let scope = folder(identity)
        let retired = scope.appendingPathComponent(".done-" + entry.id.uuidString, isDirectory: true)
        try files.moveItem(at: itemFolder(scope, entry.id), to: retired)
        try? files.removeItem(at: retired)
    }
    func data(for entry: OfflineUpload, identity: String) async throws -> Data {
        try await Self.verifiedBytes(original(itemFolder(folder(identity), entry.id)), entry: entry)
    }
    private nonisolated static func verifiedBytes(_ path: URL, entry: OfflineUpload) async throws -> Data {
        let data = try read(path, max: entry.byteCount)
        guard data.count == entry.byteCount, Data(SHA256.hash(data: data)) == entry.digest else { throw OfflineUploadError.damaged }
        return data
    }
    private nonisolated static func read(_ path: URL, max: Int) throws -> Data {
        let attributes = try path.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink == false, let size = attributes.fileSize, size <= max else { throw OfflineUploadError.tooLarge }
        let handle = try FileHandle(forReadingFrom: path)
        defer { try? handle.close() }
        var result = Data()
        while let block = try handle.read(upToCount: min(1024 * 1024, max + 1 - result.count)), !block.isEmpty {
            result.append(block)
            guard result.count <= max else { throw OfflineUploadError.tooLarge }
        }
        return result
    }
    nonisolated static func pickedBytes(_ url: URL) async throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<Data, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { coordinated in
            result = Result { try read(coordinated, max: maxPDFBytes) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw OfflineUploadError.invalidPDF }
        return try result.get()
    }
}
