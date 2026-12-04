import XCTest
@testable import Paperview

@MainActor final class OfflineAccessTests: XCTestCase {
    private var directory: URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    private let user = SpaceIdentity(id: "member", email: "synthetic@example.invalid", nickname: "Fixture", isAdmin: false, approved: true)
    private func api(_ token: String, host: String = "fixture.invalid", path: String = "/") throws -> SpaceAPI {
        let cookie = try XCTUnwrap(HTTPCookie(properties: [.name: "space_session", .value: token, .domain: host,
            .path: path, .secure: "TRUE", .expires: Date().addingTimeInterval(2 * OfflineAccess.lifetime), HTTPCookiePropertyKey("HttpOnly"): "TRUE"]))
        return SpaceAPI(origin: URL(string: "https://fixture.invalid")!, cookies: [cookie])
    }
    func testRestorationRequiresSameCookieAndFreshMemberAccount() throws {
        let dir = directory; defer { try? FileManager.default.removeItem(at: dir) }
        var time = Date(); let store = LeaseStore(directory: dir, now: { time })
        let member = try api("synthetic-session-value")
        try member.bindAccount(user.id)
        let joined = SpaceSummary(id: "space", title: "Offline fixture", visibility: "private", creatorId: user.id, revision: 1, member: true, shared: false, createdAt: 0)
        var publicSpace = joined; publicSpace.id = "another"; publicSpace.member = false
        try store.record(api: member, user: user, listing: SpaceListing(spaces: [joined, publicSpace], requests: [], outgoing: []))
        let fresh = LeaseStore(directory: dir, now: { time })
        XCTAssertEqual(fresh.lease(for: try api("synthetic-session-value"))?.spaces, [joined])
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: []).first)
        let disk = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(disk.contains("synthetic-session-value")); XCTAssertFalse(disk.contains(user.email)); XCTAssertFalse(disk.contains(publicSpace.id))
        XCTAssertNil(fresh.lease(for: try api("different")))
        XCTAssertNil(fresh.lease(for: try api("synthetic-session-value", host: "accounts.invalid")))
        XCTAssertNil(fresh.lease(for: try api("synthetic-session-value", path: "/other")))
        let switched = try api("synthetic-session-value"); try switched.bindAccount("different")
        XCTAssertNil(fresh.lease(for: switched))
        time = time.addingTimeInterval(OfflineAccess.lifetime + 1)
        XCTAssertNil(fresh.lease(for: member))
        fresh.revoke(api: member)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
