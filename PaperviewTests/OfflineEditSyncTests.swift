import Foundation
import XCTest
@testable import Paperview

private final class EditSyncProtocol: URLProtocol {
    static var reply: ((URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (code, data) = try XCTUnwrap(Self.reply)(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

@MainActor final class OfflineEditSyncTests: XCTestCase {
    private final class Access {
        var identity: String?
        var time = Date()
    }
    private struct Fixture {
        let root: URL
        let api: SpaceAPI
        let library: OfflineLibrary
        let access: Access
        var readers: URL { root.appendingPathComponent("readers") }
        var boards: URL { root.appendingPathComponent("boards") }
        @MainActor func coordinator() -> OfflineEditSync {
            OfflineEditSync(api: api, readerDirectory: readers, boardDirectory: boards, library: library, isActive: { true })
        }
        @MainActor func paper() -> PaperSession {
            PaperSession(api: api, paperID: "paper", storageDirectory: readers, library: library)
        }
    }
    private func fixture() throws -> Fixture {
        let origin = URL(string: "https://\(UUID().uuidString.lowercased()).invalid")!
        let api = SpaceAPI(origin: origin, cookies: [], protocolClasses: [EditSyncProtocol.self])
        try api.bindAccount("fixture")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let access = Access(); access.identity = api.storageIdentity
        let library = OfflineLibrary(directory: root.appendingPathComponent("pins"), now: { access.time },
                                     identity: { _ in access.identity }, permits: { _, id in id == "space" })
        addTeardownBlock { try? FileManager.default.removeItem(at: root); EditSyncProtocol.reply = nil }
        return Fixture(root: root, api: api, library: library, access: access)
    }
    private let me = Data(#"{"user":{"id":"fixture","email":"fixture@example.invalid","nickname":"Synthetic","is_admin":false,"approved":true}}"#.utf8)
    private let pdf = Data("%PDF-fixture".utf8)
    private func annotation(_ text: String) -> PaperAnnotation {
        PaperAnnotation(id: "annotation", page: 1, type: .text, color: "#000", x: 0.3, y: 0.2, text: text)
    }
    private func metadata(annotations: [PaperAnnotation], revision: Int = 1) -> PaperMetadata {
        PaperMetadata(paper: .init(id: "paper", title: "Synthetic", spaceID: "space"), annotations: annotations,
                      revision: revision, canEdit: true, guest: false, presenters: [], selfID: "fixture")
    }
    private func seedPaper(_ f: Fixture, base: PaperMetadata) async throws -> PaperSession {
        let me = me, pdf = pdf, remote = try JSONEncoder().encode(base)
        EditSyncProtocol.reply = { request in
            switch request.url?.path {
            case "/api/me": return (200, me)
            case "/api/papers/paper": return (200, remote)
            case "/api/papers/paper/file": return (200, pdf)
            default: XCTFail("Unexpected request \(request)"); throw PaperError.invalidResponse
            }
        }
        try f.library.savePaper(api: f.api, metadata: base, pdf: pdf, create: true)
        let editor = f.paper()
        _ = try await editor.open()
        try editor.edit(annotation("local"), id: "annotation")
        return editor
    }
    func testHiddenEditorBlocksClosedSyncAndSecondWriterThenClosedPaperSavesWithoutPDFGET() async throws {
        let f = try fixture(), base = metadata(annotations: [])
        var hidden: PaperSession? = try await seedPaper(f, base: base)
        let coordinator = f.coordinator(), me = me, remote = try JSONEncoder().encode(base)
        var saves = 0
        EditSyncProtocol.reply = { request in
            switch request.url?.path {
            case "/api/me": return (200, me)
            case "/api/papers/paper": return (200, remote)
            case "/api/papers/paper/annotations":
                XCTAssertEqual(request.httpMethod, "PUT"); saves += 1
                return (200, Data(#"{"revision":2}"#.utf8))
            default: XCTFail("Closed sync fetched more than metadata: \(request)"); throw PaperError.invalidResponse
            }
        }
        let duplicate = f.paper()
        do { _ = try await duplicate.open(); XCTFail("A second session opened the same journal") }
        catch PaperError.invalidResponse {}
        await coordinator.drain()?.value
        XCTAssertEqual(saves, 0)
        XCTAssertEqual(hidden?.annotations.map(\.text), ["local"])
        hidden = nil
        await coordinator.drain()?.value
        await coordinator.drain()?.value
        XCTAssertEqual(saves, 1)
        let cached = try XCTUnwrap(f.library.paper(api: f.api, id: "paper"))
        XCTAssertEqual(cached.metadata.annotations.map(\.text), ["local"])
        XCTAssertEqual(cached.pdf, pdf)
    }
    func testPaperConflictAndLeaseLossRetainPendingJournal() async throws {
        let f = try fixture(), base = metadata(annotations: [annotation("original")])
        let file = f.paper().journalURL(f.api.storageIdentity)
        _ = try await seedPaper(f, base: base)
        let before = try Data(contentsOf: file)
        let newer = try JSONEncoder().encode(metadata(annotations: [annotation("remote")], revision: 2)), me = me
        var reads = 0
        EditSyncProtocol.reply = { request in
            if request.url?.path == "/api/me" { return (200, me) }
            XCTAssertEqual(request.url?.path, "/api/papers/paper")
            XCTAssertEqual(request.httpMethod, "GET")
            reads += 1
            return (200, newer)
        }
        let coordinator = f.coordinator()
        let identity = f.access.identity
        f.access.identity = nil
        XCTAssertNil(coordinator.drain())
        f.access.identity = identity
        await coordinator.drain()?.value
        await coordinator.drain()?.value
        XCTAssertEqual(reads, 1, "A conflict should not generate repeated automatic network traffic")
        let bytes = try Data(contentsOf: file)
        // Encoding order is not stable; no annotation intent may be discarded.
        for data in [before, bytes] {
            let journal = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let pending = try XCTUnwrap(journal["pending"] as? [String: [String: Any]])
            XCTAssertEqual((pending["annotation"]?["local"] as? [String: Any])?["text"] as? String, "local")
        }
    }
    func testFreshDocumentDenialInvalidatesPinButPreservesDraft() async throws {
        let f = try fixture(), base = metadata(annotations: [])
        let file = f.paper().journalURL(f.api.storageIdentity)
        _ = try await seedPaper(f, base: base)
        let before = try Data(contentsOf: file), me = me
        EditSyncProtocol.reply = { request in
            if request.url?.path == "/api/me" { return (200, me) }
            XCTAssertEqual(request.url?.path, "/api/papers/paper")
            XCTAssertEqual(request.httpMethod, "GET")
            return (403, Data(#"{"detail":"Membership revoked"}"#.utf8))
        }
        let coordinator = f.coordinator()
        await coordinator.drain()?.value
        XCTAssertFalse(f.library.contains(api: f.api, kind: .paper, id: "paper"))
        XCTAssertEqual(try Data(contentsOf: file), before)
    }
    func testExpiredPinIsNeverReadOfflineButItsDraftCanReconcileUnderCurrentLease() async throws {
        let f = try fixture(), base = metadata(annotations: [])
        let file = f.paper().journalURL(f.api.storageIdentity)
        _ = try await seedPaper(f, base: base)
        f.access.time.addTimeInterval(OfflineAccess.lifetime + 1)
        XCTAssertTrue(f.library.entries(api: f.api).isEmpty)
        XCTAssertNil(try f.library.paper(api: f.api, id: "paper"))
        let me = me, remote = try JSONEncoder().encode(base)
        var puts = 0
        EditSyncProtocol.reply = { request in
            switch request.url?.path {
            case "/api/me": return (200, me)
            case "/api/papers/paper": return (200, remote)
            case "/api/papers/paper/annotations":
                puts += 1
                return (200, Data(#"{"revision":2}"#.utf8))
            default: XCTFail("Expired pin attempted to load its original: \(request)"); throw PaperError.invalidResponse
            }
        }
        let coordinator = f.coordinator()
        await coordinator.drain()?.value
        XCTAssertEqual(puts, 1)
        XCTAssertNil(try f.library.paper(api: f.api, id: "paper"))
        let journal = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertTrue((journal["pending"] as? [String: Any])?.isEmpty == true)
    }
    func testClosedBoardSavesAfterFreshMemberReadAndSkipsCleanJournal() async throws {
        let f = try fixture(), me = me
        let summary = SpaceSummary(id: "space", title: "Synthetic", visibility: "private", creatorId: "fixture", revision: 1, member: true, shared: false, createdAt: 0)
        let board = SpaceSnapshot(space: summary, board: .empty, creators: [:], papers: [])
        let snapshot = try JSONEncoder().encode(board)
        try f.library.saveBoard(api: f.api, snapshot: board, create: true)
        var gets = 0, puts = 0
        EditSyncProtocol.reply = { request in
            switch request.url?.path {
            case "/api/me": return (200, me)
            case "/api/spaces/space": gets += 1; return (200, snapshot)
            case "/api/spaces/space/board":
                XCTAssertEqual(request.httpMethod, "PUT"); puts += 1
                return (200, Data(#"{"revision":2}"#.utf8))
            default: XCTFail("Unexpected request \(request)"); throw PaperError.invalidResponse
            }
        }
        func draft() async throws {
            let editor = BoardSession(api: f.api, spaceID: "space", storageDirectory: f.boards)
            try await editor.open()
            var text = BoardElement(kind: .text, id: "draft"); text.text = "Closed board edit"
            try editor.edit(.init(elements: [text]))
        }
        try await draft()
        let coordinator = f.coordinator()
        await coordinator.drain()?.value
        let restarted = f.coordinator()
        await restarted.drain()?.value // Consult the durable clean flag without an in-memory receipt.
        XCTAssertEqual(gets, 2)
        XCTAssertEqual(puts, 1)
        XCTAssertEqual(try f.library.board(api: f.api, id: "space")?.space.revision, 2)
    }
}
