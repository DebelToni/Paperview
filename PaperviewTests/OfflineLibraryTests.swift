import XCTest
@testable import Paperview

@MainActor private final class OfflinePaperFixture: PaperService {
    var storageIdentity = "account-a"
    var metadataError: Error?
    var pdfError: Error?
    var onPDF: (() -> Void)?
    var saves = 0
    var remote = PaperMetadata(paper: .init(id: "paper", title: "Paper", spaceID: "space"), annotations: [],
                               revision: 1, canEdit: true, guest: false, presenters: [], selfID: "author")
    let body = Data("%PDF-fixture".utf8)
    func metadata(paperID: String) async throws -> PaperMetadata {
        if let metadataError { throw metadataError }; return remote
    }
    func pdf(paperID: String) async throws -> Data {
        onPDF?()
        if let pdfError { throw pdfError }; return body
    }
    func save(paperID: String, revision: Int, annotations: [PaperAnnotation]) async throws -> Int {
        guard remote.revision == revision else { throw PaperError.http(409, "revision") }
        saves += 1; remote.annotations = annotations; remote.revision += 1; return remote.revision
    }
}

@MainActor private final class OfflinePaperEnvironment {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let api = SpaceAPI(origin: URL(string: "http://127.0.0.1:9")!, cookies: [])
    let service = OfflinePaperFixture()
    var owner: String? = "account-a"
    var allowed = Set(["space", "other"])
    var now = Date()
    lazy var library = OfflineLibrary(directory: root.appendingPathComponent("pins"), now: { [unowned self] in now },
        identity: { [unowned self] _ in owner }, permits: { [unowned self] _, space in allowed.contains(space) })
    var journalDirectory: URL { root.appendingPathComponent("drafts") }
    func session() -> PaperSession {
        PaperSession(api: service, paperID: "paper", storageDirectory: journalDirectory, library: library, offlineAPI: api)
    }
    func close() { try? FileManager.default.removeItem(at: root) }
}

@MainActor final class OfflineLibraryTests: XCTestCase {
    private func note(_ text: String) -> PaperAnnotation {
        PaperAnnotation(id: "note", page: 1, type: .text, color: "#007aff", x: 0.1, y: 0.2, text: text)
    }

    func testPinColdOpenAndConflictAfterReconnect() async throws {
        let env = OfflinePaperEnvironment(); defer { env.close() }
        env.service.remote.annotations = [note("base")]
        let online = env.session()
        _ = try await online.open()
        XCTAssertTrue(env.library.entries(api: env.api).isEmpty, "Online access alone must not create a pin")
        try await online.pin { $0 == env.service.body }
        XCTAssertEqual(env.library.entries(api: env.api).map(\.id), ["paper"])
        env.service.metadataError = URLError(.notConnectedToInternet)
        let offline = env.session()
        let pdf = try await offline.open()
        XCTAssertEqual(pdf, env.service.body)
        XCTAssertTrue(offline.openedOffline)
        try offline.edit([.init(id: "note", original: note("base"), value: note("offline"), native: Data([1, 2]))])
        let relaunched = env.session(); _ = try await relaunched.open()
        XCTAssertEqual(relaunched.annotations, [note("offline")])
        XCTAssertEqual(relaunched.nativeStroke(for: note("offline")), Data([1, 2]))
        env.service.metadataError = nil
        env.service.remote.annotations = [note("server")]; env.service.remote.revision += 1
        await relaunched.refresh()
        XCTAssertFalse(relaunched.openedOffline)
        XCTAssertEqual(relaunched.conflicts.first?.remote, note("server"))
        XCTAssertEqual(env.service.saves, 0)
        try relaunched.resolve(id: "note", keepMine: true); await relaunched.refresh()
        XCTAssertEqual(env.service.remote.annotations, [note("offline")])
    }

    func testPDFDenialPurgesPinButKeepsDraftAndBlocksLaterFallback() async throws {
        let env = OfflinePaperEnvironment(); defer { env.close() }
        let online = env.session(); _ = try await online.open(); try await online.pin { _ in true }
        try online.edit(note("pending"), id: "note")
        env.service.pdfError = PaperError.http(403, "denied")
        do { _ = try await env.session().open(); XCTFail("Forbidden PDF must not use a cached original") }
        catch PaperError.http(403, _) {} catch { XCTFail("\(error)") }
        XCTAssertTrue(env.library.entries(api: env.api).isEmpty)
        env.service.pdfError = URLError(.notConnectedToInternet)
        do { _ = try await env.session().open(); XCTFail("A denial must survive a new reader") }
        catch let error as URLError { XCTAssertEqual(error.code, .notConnectedToInternet) }
        env.service.pdfError = nil
        let restored = env.session(); _ = try await restored.open()
        XCTAssertEqual(restored.annotations, [note("pending")])
        XCTAssertTrue(env.library.entries(api: env.api).isEmpty, "Normal open must not recreate a removed pin")
    }

    func testPublicDowngradeFollowedByDroppedPDFDoesNotFallBack() async throws {
        let env = OfflinePaperEnvironment(); defer { env.close() }
        let session = env.session(); _ = try await session.open(); try await session.pin { _ in true }
        env.service.remote.canEdit = false; env.service.remote.selfID = nil
        env.service.pdfError = URLError(.networkConnectionLost)
        do { _ = try await env.session().open(); XCTFail("Public metadata invalidates a prior member pin") }
        catch let error as URLError { XCTAssertEqual(error.code, .networkConnectionLost) }
        XCTAssertTrue(env.library.entries(api: env.api).isEmpty)
        env.service.remote.canEdit = true; env.service.remote.guest = true
        XCTAssertThrowsError(try env.library.savePaper(api: env.api, metadata: env.service.remote, pdf: env.service.body, create: true))
    }

    func testPerPinExpiryAccountIsolationAndSpaceScopedPurge() async throws {
        let env = OfflinePaperEnvironment(); defer { env.close() }
        let session = env.session(); _ = try await session.open(); try await session.pin { _ in true }
        var other = env.service.remote; other.paper.id = "another"; other.paper.spaceID = "other"
        try env.library.savePaper(api: env.api, metadata: other, pdf: env.service.body, create: true)
        env.service.metadataError = URLError(.notConnectedToInternet)
        let offline = env.session(); _ = try await offline.open()
        env.owner = "account-b"
        XCTAssertTrue(env.library.entries(api: env.api).isEmpty)
        offline.recheckAccess(); XCTAssertNil(offline.metadata)
        env.owner = "account-a"
        env.allowed.remove("space")
        XCTAssertEqual(env.library.entries(api: env.api).map(\.id), ["another"])
        env.library.purgeSpace(api: env.api, spaceID: "space")
        env.allowed.insert("space")
        XCTAssertEqual(env.library.entries(api: env.api).map(\.id), ["another"])
        env.now = env.now.addingTimeInterval(OfflineAccess.lifetime)
        XCTAssertTrue(env.library.entries(api: env.api).isEmpty)
        XCTAssertTrue(env.library.contains(api: env.api, kind: .paper, id: "another"), "An expired pin remains removable or refreshable online")
        try env.library.unpin(api: env.api, kind: .paper, id: "another")
        XCTAssertFalse(env.library.contains(api: env.api, kind: .paper, id: "another"))
    }

    func testPinInFlightCannotRecreateDownloadAfterInvalidation() async throws {
        let env = OfflinePaperEnvironment(); defer { env.close() }
        let session = env.session(); _ = try await session.open()
        env.service.onPDF = { [weak env] in
            guard let env else { return }
            env.library.invalidate(api: env.api, kind: .paper, id: "paper")
        }
        do { try await session.pin { _ in true }; XCTFail("A racing pin must not revive the removed download") }
        catch PaperError.invalidResponse {} catch { XCTFail("\(error)") }
        XCTAssertTrue(env.library.entries(api: env.api).isEmpty)
    }

    func testProtectedFilesHonorSizeBoundAndExcludeBackups() throws {
        let env = OfflinePaperEnvironment(); defer { env.close() }
        let file = env.journalDirectory.appendingPathComponent("fixture.json")
        try ProtectedLocalFiles.write(Data([1, 2]), to: file, limit: 2)
        XCTAssertEqual(try ProtectedLocalFiles.read(file, limit: 2), Data([1, 2]))
        XCTAssertEqual(try env.journalDirectory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertThrowsError(try ProtectedLocalFiles.read(file, limit: 1))
        XCTAssertThrowsError(try ProtectedLocalFiles.write(Data([0, 0, 0]), to: file, limit: 2))
        XCTAssertEqual(try ProtectedLocalFiles.read(file, limit: 2), Data([1, 2]))
    }
}
