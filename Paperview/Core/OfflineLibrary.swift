import Foundation
import CryptoKit

@MainActor final class OfflineLibrary {
    enum Kind: String, Codable { case paper, board }
    struct Entry: Codable, Equatable, Identifiable {
        var kind: Kind
        var id: String
        var spaceID: String
        var title: String
    }
    struct EditSyncPin {
        let kind: Kind
        let id: String
        let spaceID: String
    }
    private struct Header: Codable {
        let entry: Entry
        let authorizedAt: Date
        let revision: Int
        let metadataSize: Int
    }
    private static let headerLimit = 8 * 1024
    private static let metadataLimit = 25 * 1024 * 1024
    private static let pdfLimit = 40 * 1024 * 1024 + 1024
    private static let fileLimit = headerLimit + metadataLimit + pdfLimit + 4
    private static let accountLimit = 256 * 1024 * 1024
    private static let itemLimit = 48
    static let shared = OfflineLibrary(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("OfflineLibrary-v1", isDirectory: true))

    private let directory: URL
    private let now: () -> Date
    private let identity: (SpaceAPI) -> String?
    private let permits: (SpaceAPI, String) -> Bool
    private var invalidated: Set<URL> = []
    private(set) var removalGeneration = 0

    init(directory: URL, now: @escaping () -> Date = Date.init,
         identity: ((SpaceAPI) -> String?)? = nil, permits: ((SpaceAPI, String) -> Bool)? = nil) {
        self.directory = directory; self.now = now
        self.identity = identity ?? { OfflineAccess.current(api: $0) }
        self.permits = permits ?? { OfflineAccess.permits(api: $0, spaceID: $1) }
    }

    func accountIdentity(api: SpaceAPI) -> String? { identity(api) }
    func revocationIdentity(api: SpaceAPI) -> String? { identity(api) ?? OfflineAccess.revocationIdentity(api: api) }
    func allows(api: SpaceAPI, spaceID: String) -> Bool { identity(api) != nil && permits(api, spaceID) }

    private func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private func folder(_ owner: String) -> URL { directory.appendingPathComponent(digest(owner), isDirectory: true) }
    private func location(_ owner: String, _ kind: Kind, _ id: String) -> URL {
        folder(owner).appendingPathComponent(digest(kind.rawValue + "\n" + id) + ".pin")
    }
    private func files(_ owner: String) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder(owner), includingPropertiesForKeys: [.fileSizeKey])) ?? [])
            .filter { $0.pathExtension == "pin" }
    }
    private func header(_ handle: FileHandle) throws -> Header {
        let prefix = try handle.read(upToCount: 4) ?? Data()
        guard prefix.count == 4 else { throw PaperError.invalidResponse }
        let count = prefix.reduce(0) { ($0 << 8) | Int($1) }
        guard (1...Self.headerLimit).contains(count), let bytes = try handle.read(upToCount: count), bytes.count == count else {
            throw PaperError.invalidResponse
        }
        let value = try JSONDecoder().decode(Header.self, from: bytes)
        guard (1...Self.metadataLimit).contains(value.metadataSize) else { throw PaperError.invalidResponse }
        return value
    }
    private func denialKey(_ url: URL) -> String { "OfflineLibrary.removed." + digest(url.path) }
    private func info(_ url: URL) throws -> Header {
        guard !invalidated.contains(url), !UserDefaults.standard.bool(forKey: denialKey(url)) else { throw PaperError.unauthorized }
        _ = try ProtectedLocalFiles.size(url, limit: Self.fileLimit)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try header(handle)
    }
    private func fresh(_ header: Header) -> Bool {
        let age = now().timeIntervalSince(header.authorizedAt)
        return age >= 0 && age < OfflineAccess.lifetime
    }
    func entries(api: SpaceAPI) -> [Entry] {
        guard let owner = identity(api) else { return [] }
        return files(owner).compactMap { url -> Entry? in
            guard let header = try? info(url), fresh(header), permits(api, header.entry.spaceID),
                  url == location(owner, header.entry.kind, header.entry.id) else { return nil }
            return header.entry
        }.sorted { ($0.title.lowercased(), $0.kind.rawValue, $0.id) < ($1.title.lowercased(), $1.kind.rawValue, $1.id) }
    }
    // A current lease can discover the journal scope of an expired pin, but
    // only the document's fresh online response can authorize synchronization.
    func editSyncEntries(api: SpaceAPI) -> [EditSyncPin] {
        guard let owner = identity(api) else { return [] }
        return files(owner).compactMap { url -> EditSyncPin? in
            guard let entry = try? info(url).entry, permits(api, entry.spaceID),
                  url == location(owner, entry.kind, entry.id) else { return nil }
            return EditSyncPin(kind: entry.kind, id: entry.id, spaceID: entry.spaceID)
        }.sorted { ($0.kind.rawValue, $0.id) < ($1.kind.rawValue, $1.id) }
    }
    func allowsEditSync(api: SpaceAPI, entry: EditSyncPin) -> Bool {
        selected(api: api, kind: entry.kind, id: entry.id)?.1.entry.spaceID == entry.spaceID
    }
    private func selected(api: SpaceAPI, kind: Kind, id: String) -> (URL, Header)? {
        guard let owner = identity(api) else { return nil }
        let url = location(owner, kind, id)
        guard let header = try? info(url), header.entry.kind == kind, header.entry.id == id, permits(api, header.entry.spaceID) else { return nil }
        return (url, header)
    }
    func contains(api: SpaceAPI, kind: Kind, id: String) -> Bool { selected(api: api, kind: kind, id: id) != nil }
    func isAvailable(api: SpaceAPI, kind: Kind, id: String) -> Bool {
        selected(api: api, kind: kind, id: id).map { fresh($0.1) } ?? false
    }

    private func save<T: Encodable>(api: SpaceAPI, entry: Entry, revision: Int, value: T, pdf: Data?, create: Bool) throws {
        guard let owner = identity(api), permits(api, entry.spaceID) else {
            if create { throw PaperError.unauthorized }; return
        }
        let url = location(owner, entry.kind, entry.id)
        let prior = try? info(url)
        if !create && prior == nil { return }
        if let prior {
            guard prior.entry.spaceID == entry.spaceID, prior.revision <= revision else { throw PaperError.invalidResponse }
        }
        let metadata = try JSONEncoder().encode(value)
        let header = try JSONEncoder().encode(Header(entry: entry, authorizedAt: now(), revision: revision, metadataSize: metadata.count))
        guard header.count <= Self.headerLimit, metadata.count <= Self.metadataLimit, (pdf?.count ?? 0) <= Self.pdfLimit else { throw PaperError.oversized }
        let count = header.count
        var encoded = Data([UInt8((count >> 24) & 255), UInt8((count >> 16) & 255), UInt8((count >> 8) & 255), UInt8(count & 255)])
        encoded.append(header); encoded.append(metadata)
        if let pdf { encoded.append(pdf) }
        let others = files(owner).filter { $0 != url }
        guard others.count < Self.itemLimit,
              others.reduce(encoded.count, { $0 + ((try? ProtectedLocalFiles.size($1, limit: Self.fileLimit)) ?? Self.accountLimit) }) <= Self.accountLimit else {
            throw PaperError.oversized
        }
        try ProtectedLocalFiles.write(encoded, to: url, limit: Self.fileLimit)
        invalidated.remove(url)
        UserDefaults.standard.removeObject(forKey: denialKey(url))
    }
    private func load<T: Decodable>(api: SpaceAPI, kind: Kind, id: String) throws -> (Entry, T, Data)? {
        guard let (url, expected) = selected(api: api, kind: kind, id: id), fresh(expected) else { return nil }
        let size = try ProtectedLocalFiles.size(url, limit: Self.fileLimit)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let header = try header(handle)
        let offset = Int(try handle.offset())
        guard header.entry == expected.entry, header.authorizedAt == expected.authorizedAt,
              header.metadataSize <= size - offset,
              let data = try handle.read(upToCount: header.metadataSize), data.count == header.metadataSize else { throw PaperError.invalidResponse }
        let tail = size - offset - header.metadataSize
        guard (kind == .paper ? (5...Self.pdfLimit).contains(tail) : tail == 0) else { throw PaperError.invalidResponse }
        let pdf = tail > 0 ? (try handle.read(upToCount: tail) ?? Data()) : Data()
        guard pdf.count == tail else { throw PaperError.invalidResponse }
        return (header.entry, try JSONDecoder().decode(T.self, from: data), pdf)
    }

    func savePaper(api: SpaceAPI, metadata: PaperMetadata, pdf: Data, create: Bool = false) throws {
        guard metadata.canEdit, !metadata.guest else { throw PaperError.unauthorized }
        guard pdf.starts(with: Data("%PDF-".utf8)) else { throw PaperError.invalidResponse }
        var snapshot = metadata; snapshot.presenters = []
        let paper = snapshot.paper
        try save(api: api, entry: Entry(kind: .paper, id: paper.id, spaceID: paper.spaceID, title: paper.title), revision: snapshot.revision, value: snapshot, pdf: pdf, create: create)
    }
    func paper(api: SpaceAPI, id: String) throws -> (metadata: PaperMetadata, pdf: Data)? {
        guard let (entry, metadata, pdf): (Entry, PaperMetadata, Data) = try load(api: api, kind: .paper, id: id) else { return nil }
        guard metadata.canEdit, !metadata.guest, metadata.paper.id == id, metadata.paper.spaceID == entry.spaceID,
              pdf.starts(with: Data("%PDF-".utf8)) else { throw PaperError.invalidResponse }
        return (metadata, pdf)
    }
    func saveBoard(api: SpaceAPI, snapshot: SpaceSnapshot, create: Bool = false) throws {
        guard snapshot.space.member else { throw PaperError.unauthorized }
        var copy = snapshot; copy.papers = []
        let space = copy.space
        try save(api: api, entry: Entry(kind: .board, id: space.id, spaceID: space.id, title: space.title), revision: copy.space.revision, value: copy, pdf: nil, create: create)
    }
    func board(api: SpaceAPI, id: String) throws -> SpaceSnapshot? {
        guard let (_, snapshot, _): (Entry, SpaceSnapshot, Data) = try load(api: api, kind: .board, id: id) else { return nil }
        guard snapshot.space.member, snapshot.space.id == id else { throw PaperError.invalidResponse }
        return snapshot
    }

    private func remove(_ url: URL) throws {
        removalGeneration &+= 1
        invalidated.insert(url)
        do { try FileManager.default.removeItem(at: url) }
        catch CocoaError.fileNoSuchFile { }
        catch CocoaError.fileReadNoSuchFile { }
        catch {
            // Fail closed on relaunch if file protection or local I/O prevents removal.
            UserDefaults.standard.set(true, forKey: denialKey(url))
            throw error
        }
        invalidated.remove(url)
        UserDefaults.standard.removeObject(forKey: denialKey(url))
    }
    func unpin(api: SpaceAPI, kind: Kind, id: String) throws {
        guard let owner = identity(api) else { throw PaperError.unauthorized }
        try remove(location(owner, kind, id))
    }
    func invalidate(api: SpaceAPI, kind: Kind, id: String) {
        guard let owner = revocationIdentity(api: api) else { return }
        invalidate(identity: owner, kind: kind, id: id)
    }
    func invalidate(identity: String, kind: Kind, id: String) {
        try? remove(location(identity, kind, id))
    }
    func purgeSpace(api: SpaceAPI, spaceID: String) {
        guard let owner = revocationIdentity(api: api) else { return }
        purgeSpace(identity: owner, spaceID: spaceID)
    }
    func purgeSpace(identity owner: String, spaceID: String) {
        for url in files(owner) {
            if (try? info(url))?.entry.spaceID == spaceID || url == location(owner, .board, spaceID) { try? remove(url) }
        }
    }
    func purgeAccount(identity: String) {
        for url in files(identity) { try? remove(url) }
        try? FileManager.default.removeItem(at: folder(identity))
    }
}
