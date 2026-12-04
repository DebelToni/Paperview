import XCTest
@testable import Paperview

private final class UploadMockProtocol: URLProtocol {
    static var reply: ((URLRequest) throws -> (Int, Data, [String: String]))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, data, headers) = try XCTUnwrap(Self.reply)(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

@MainActor final class OfflineUploadsTests: XCTestCase {
    private let origin = URL(string: "https://upload.fixture.invalid")!
    private let account = "fixture-account"
    private let destination = SpaceSummary(id: "destination", title: "Fixture", visibility: "private", creatorId: "fixture-account", revision: 1, member: true, shared: false, createdAt: 0)
    private let pdf = Data("%PDF-1.6\noriginal synthetic bytes\n%%EOF".utf8)
    private let me = Data(#"{"user":{"id":"fixture-account","email":"a@example.invalid","nickname":"A","approved":true,"is_admin":false}}"#.utf8)
    private let uploaded = Data(#"{"paper":{"id":"uploaded","title":"Synthetic","space_id":"destination","is_read":false},"revision":2}"#.utf8)
    private var identity: String { origin.absoluteString + "\naccount:" + account }
    private var grant: OfflineAccess.Lease {
        OfflineAccess.Lease(origin: origin.absoluteString, accountID: account, sessionDigest: "fixture-only", validated: .distantPast, expires: .distantFuture, spaces: [destination])
    }
    private func cookie(_ value: String = "fixture", attributes: String = "Path=/; Secure; HttpOnly", for url: URL? = nil) throws -> HTTPCookie {
        try XCTUnwrap(HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": "space_session=\(value); \(attributes)"], for: url ?? origin).first)
    }
    private func api(cookies: [HTTPCookie]? = nil) throws -> SpaceAPI {
        SpaceAPI(origin: origin, cookies: try cookies ?? [cookie()], protocolClasses: [UploadMockProtocol.self])
    }
    override func tearDown() { UploadMockProtocol.reply = nil; super.tearDown() }

    func testStoreReopensOriginalAndHidesOtherPrincipalsAndDestinations() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = OfflineUploadsStore(directory: root)
        try store.stage(identity: identity, spaceID: destination.id, data: pdf, filename: "Fixture.pdf")
        try store.stage(identity: identity, spaceID: "different-space", data: pdf, filename: "Unrelated.pdf")
        let restarted = OfflineUploadsStore(directory: root)
        let item = try XCTUnwrap(restarted.entries(identity: identity).first { $0.spaceID == destination.id })
        let read = try await restarted.data(for: item, identity: identity)
        XCTAssertEqual(read, pdf)
        XCTAssertTrue(try restarted.entries(identity: "https://other.invalid\naccount:fixture-account").isEmpty)
        XCTAssertTrue(try restarted.entries(identity: "https://upload.fixture.invalid\naccount:another").isEmpty)
        var lease: OfflineAccess.Lease? = grant
        let uploads = OfflineUploads(api: try api(), storageDirectory: root, lease: { lease })
        uploads.setAccess(accountID: account, spaces: [destination])
        XCTAssertEqual(try uploads.pending().files.map(\.id), [item.id])
        XCTAssertEqual(try uploads.pending().unavailable, 1)
        let preview = try await uploads.preview(item)
        XCTAssertEqual(preview, pdf)
        lease = nil
        XCTAssertFalse(uploads.canPreview(item))
        XCTAssertTrue(try uploads.pending().files.isEmpty)
        XCTAssertNil(uploads.drain())
        do { try await uploads.enqueue(spaceID: destination.id, data: pdf, filename: "Expired.pdf"); XCTFail("Accepted an expired lease") }
        catch OfflineUploadError.unavailable {}
        XCTAssertEqual(try restarted.entries(identity: identity).count, 2)
    }

    func testStoreRejectsInvalidPDFAndDoesNotEvictAtQuota() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = OfflineUploadsStore(directory: root)
        XCTAssertThrowsError(try store.stage(identity: identity, spaceID: destination.id, data: Data("not a PDF".utf8), filename: "Fake.pdf")) { error in
            guard case OfflineUploadError.invalidPDF = error else { return XCTFail("\(error)") }
        }
        for _ in 0..<OfflineUploadsStore.maxFiles { try store.stage(identity: identity, spaceID: destination.id, data: pdf, filename: "Fixture.pdf") }
        let before = try store.entries(identity: identity).map(\.id)
        XCTAssertThrowsError(try store.stage(identity: "different account", spaceID: destination.id, data: pdf, filename: "Overflow.pdf")) { error in
            guard case OfflineUploadError.full = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(try store.entries(identity: identity).map(\.id), before)
        XCTAssertTrue(try store.entries(identity: "different account").isEmpty)
    }

    func testStoreCapsTotalBytesAcrossAccounts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = OfflineUploadsStore(directory: root)
        var maximum = pdf
        maximum.count = OfflineUploadsStore.maxPDFBytes
        let otherOwner = "https://upload.fixture.invalid\naccount:other"
        try store.stage(identity: identity, spaceID: destination.id, data: maximum, filename: "First.pdf")
        try store.stage(identity: identity, spaceID: destination.id, data: maximum, filename: "Second.pdf")
        try store.stage(identity: otherOwner, spaceID: destination.id, data: maximum, filename: "Other.pdf")
        XCTAssertThrowsError(try store.stage(identity: identity, spaceID: destination.id, data: pdf, filename: "Overflow.pdf")) { error in
            guard case OfflineUploadError.full = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(try store.entries(identity: identity).count, 2)
        XCTAssertEqual(try store.entries(identity: otherOwner).count, 1)
    }

    func testOldServerLostAcknowledgementAndRestartAlwaysUseTheSameKey() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let me = me, uploaded = uploaded, grant = grant
        let listing = try JSONEncoder().encode(SpaceListing(spaces: [destination], requests: [], outgoing: []))
        var paths: [String] = [], keys: [String] = []
        UploadMockProtocol.reply = { request in
            let path = request.url!.path
            paths.append(path)
            switch path {
            case "/api/me": return (200, me, [:])
            case "/api/spaces": return (200, listing, [:])
            case "/api/spaces/destination/offline-papers":
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "https://upload.fixture.invalid")
                XCTAssertTrue(request.value(forHTTPHeaderField: "Content-Type")?.contains("multipart/form-data") == true)
                keys.append(try XCTUnwrap(request.value(forHTTPHeaderField: "Idempotency-Key")))
                if keys.count == 1 { return (404, Data(), [:]) }
                if keys.count == 2 { throw URLError(.networkConnectionLost) }
                return (200, uploaded, [:])
            default: XCTFail("Unsafe network fallback: \(path)"); throw PaperError.invalidResponse
            }
        }
        let uploads = OfflineUploads(api: try api(), storageDirectory: root, lease: { grant })
        uploads.setAccess(accountID: account, spaces: [destination])
        try await uploads.enqueue(spaceID: destination.id, data: pdf, filename: "Fixture.pdf")
        await uploads.drain()?.value
        let oldServer = try XCTUnwrap(uploads.pending().files.first)
        XCTAssertEqual(oldServer.status, .unsupported)
        await uploads.drain()?.value
        XCTAssertEqual(try uploads.pending().files.first?.status, .offline)
        let restarted = OfflineUploads(api: try api(), storageDirectory: root, lease: { grant })
        restarted.setAccess(accountID: account, spaces: [destination])
        XCTAssertEqual(try restarted.pending().files.first?.id, oldServer.id)
        var refreshed = false
        restarted.onUploaded = { refreshed = true }
        await restarted.drain()?.value
        XCTAssertTrue(try restarted.pending().files.isEmpty)
        XCTAssertTrue(refreshed)
        XCTAssertEqual(keys, Array(repeating: oldServer.id.uuidString.lowercased(), count: 3))
        XCTAssertEqual(paths, Array(repeating: ["/api/me", "/api/spaces", "/api/spaces/destination/offline-papers"], count: 3).flatMap { $0 })
    }

    func testFreshMembershipDenialPreservesAndRedactsOriginalWithoutPosting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let me = me, grant = grant
        var nonmember = destination; nonmember.member = false
        let listing = try JSONEncoder().encode(SpaceListing(spaces: [nonmember], requests: [], outgoing: []))
        UploadMockProtocol.reply = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            return (200, request.url!.path == "/api/me" ? me : listing, [:])
        }
        let uploads = OfflineUploads(api: try api(), storageDirectory: root, lease: { grant })
        uploads.setAccess(accountID: account, spaces: [destination])
        try await uploads.enqueue(spaceID: destination.id, data: pdf, filename: "Fixture.pdf")
        await uploads.drain()?.value
        XCTAssertTrue(try uploads.pending().files.isEmpty)
        XCTAssertEqual(try uploads.pending().unavailable, 1)
        let store = OfflineUploadsStore(directory: root)
        let denied = try XCTUnwrap(store.entries(identity: identity).first)
        XCTAssertEqual(denied.status, .denied)
        XCTAssertTrue(uploads.destinations.isEmpty)
        do { try await uploads.enqueue(spaceID: destination.id, data: pdf, filename: "Another.pdf"); XCTFail("Staged to a denied destination") }
        catch OfflineUploadError.destinationDenied {}
        XCTAssertEqual(try store.entries(identity: identity).count, 1)
        let original = try await store.data(for: denied, identity: identity)
        XCTAssertEqual(original, pdf)
    }

    func testFreshIdentityMismatchDoesNotRequestMembershipOrUpload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let grant = grant
        let other = Data(String(decoding: me, as: UTF8.self).replacingOccurrences(of: account, with: "another-account").utf8)
        UploadMockProtocol.reply = { request in
            XCTAssertEqual(request.url?.path, "/api/me")
            return (200, other, [:])
        }
        var revoked = false
        let service = try api(), expected = identity
        let uploads = OfflineUploads(api: service, storageDirectory: root, lease: {
            !service.storageIdentity.contains("\n") || service.storageIdentity == expected ? grant : nil
        }, revokeLease: { revoked = true })
        uploads.setAccess(accountID: account, spaces: [destination])
        try await uploads.enqueue(spaceID: destination.id, data: pdf, filename: "Fixture.pdf")
        await uploads.drain()?.value
        XCTAssertTrue(revoked)
        XCTAssertFalse(uploads.hasAccess)
        XCTAssertTrue(try uploads.pending().files.isEmpty)
        XCTAssertEqual(try OfflineUploadsStore(directory: root).entries(identity: identity).count, 1)
    }

    func testAmbiguous413RetriesBut410KeepsOriginalWithoutFuturePost() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let me = me, grant = grant
        let listing = try JSONEncoder().encode(SpaceListing(spaces: [destination], requests: [], outgoing: []))
        var keys: [String] = []
        UploadMockProtocol.reply = { request in
            switch request.url?.path {
            case "/api/me": return (200, me, [:])
            case "/api/spaces": return (200, listing, [:])
            case "/api/spaces/destination/offline-papers":
                keys.append(try XCTUnwrap(request.value(forHTTPHeaderField: "Idempotency-Key")))
                return (keys.count == 1 ? 413 : 410, Data(), [:])
            default: XCTFail("Unexpected request"); throw PaperError.invalidResponse
            }
        }
        let uploads = OfflineUploads(api: try api(), storageDirectory: root, lease: { grant })
        uploads.setAccess(accountID: account, spaces: [destination])
        try await uploads.enqueue(spaceID: destination.id, data: pdf, filename: "Fixture.pdf")
        await uploads.drain()?.value
        XCTAssertEqual(try uploads.pending().files.first?.status, .failed)
        await uploads.drain()?.value
        let retired = try XCTUnwrap(uploads.pending().files.first)
        XCTAssertEqual(retired.status, .removedOnServer)
        XCTAssertNil(uploads.drain(retryRejected: true))
        XCTAssertEqual(keys, Array(repeating: retired.id.uuidString.lowercased(), count: 2))
        let kept = try await uploads.preview(retired)
        XCTAssertEqual(kept, pdf)
        try uploads.remove(retired)
        XCTAssertTrue(try uploads.pending().files.isEmpty)
    }

    func testLeaseCookieMustBeUnambiguousHostOnlyHttpOnlyAndSecure() throws {
        let valid = try cookie()
        XCTAssertNotNil(try api(cookies: [valid]).offlineSessionCookie)
        XCTAssertNil(try api(cookies: [valid, cookie("other", attributes: "Path=/api/spaces; Secure; HttpOnly")]).offlineSessionCookie)
        for attributes in ["Path=/; HttpOnly", "Path=/; Secure", "Path=/api; Secure; HttpOnly", "Path=/; Secure; HttpOnly; Domain=.fixture.invalid"] {
            XCTAssertNil(try api(cookies: [cookie(attributes: attributes)]).offlineSessionCookie, attributes)
        }
    }

    func testOversizedDenialIsStillABlockingHTTPStatus() async throws {
        UploadMockProtocol.reply = { _ in (403, Data("denied".utf8), ["Content-Length": "1024"]) }
        let service = try api()
        do { _ = try await service.nativeRequest(target: origin.appendingPathComponent("api/me"), limit: 1); XCTFail("Denial was ignored") }
        catch PaperError.http(403, _) {}
    }
}
