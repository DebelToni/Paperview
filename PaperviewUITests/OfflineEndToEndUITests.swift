import CryptoKit
import Foundation
import XCTest

/// Private full-stack fixture: real loopback Space and v2 authority. The
/// independent collaborator client bypasses the app's disconnect proxy.
final class OfflineEndToEndUITests: XCTestCase {
    private typealias Object = [String: Any]
    private var env: [String: String] { ProcessInfo.processInfo.environment }
    private func setting(_ suffix: String) throws -> String {
        try XCTUnwrap(env["PAPERVIEW_TEST_" + suffix], "Missing offline fixture setting: \(suffix)")
    }
    private func prepare() throws {
        guard env["PAPERVIEW_TEST_CONTROL_FILE"] != nil else { throw XCTSkip("Requires private loopback offline fixture") }
        for name in ["ORIGIN", "ACCOUNT_ORIGIN", "DIRECT", "CONTROL"] {
            let endpoint = try XCTUnwrap(URLComponents(string: setting(name)))
            guard endpoint.scheme == "http", ["127.0.0.1", "localhost", "[::1]"].contains(endpoint.host ?? ""),
                  endpoint.user == nil, endpoint.password == nil, endpoint.query == nil, endpoint.fragment == nil,
                  endpoint.path.isEmpty || endpoint.path == "/" else {
                throw XCTSkip("Offline UI fixtures require isolated loopback origins")
            }
        }
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }
    private func launch(_ app: XCUIApplication, route: String = "/", clear: Bool = false) throws {
        app.launchArguments = ["--space-test-origin=" + (try setting("ORIGIN")),
                               "--accounts-test-origin=" + (try setting("ACCOUNT_ORIGIN")),
                               "--space-test-route=" + route]
        if clear { app.launchArguments.append("--space-test-clear-web-data") }
        app.launch()
    }
    private func signIn(_ app: XCUIApplication) throws {
        try launch(app, route: "/login", clear: true)
        let web = app.webViews.firstMatch
        let email = web.textFields.firstMatch
        XCTAssertTrue(email.waitForExistence(timeout: 20)); email.tap(); email.typeText(try setting("EMAIL"))
        let password = web.secureTextFields.firstMatch
        XCTAssertTrue(password.waitForExistence(timeout: 10)); password.tap(); password.typeText(try setting("PASSWORD"))
        web.buttons["Sign in"].tap()
        XCTAssertTrue(app.tables["space.home"].waitForExistence(timeout: 25))
        try until("native signed-in dashboard", timeout: 15) { !web.exists }
    }
    private func button(_ app: XCUIApplication, _ id: String, timeout: TimeInterval = 10) -> XCUIElement {
        let view = app.buttons[id].firstMatch
        XCTAssertTrue(view.waitForExistence(timeout: timeout), "Missing button \(id)")
        return view
    }
    private func cell(_ app: XCUIApplication, _ title: String, timeout: TimeInterval = 10) -> XCUIElement {
        let row = app.cells.containing(.staticText, identifier: title).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: timeout), "Missing row \(title)")
        return row
    }
    private func snap(_ name: String) {
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = "safe-" + name; image.lifetime = .keepAlways; add(image)
    }
    private func until(_ name: String, timeout: TimeInterval = 35, _ check: () throws -> Bool) throws {
        let end = Date().addingTimeInterval(timeout)
        repeat {
            if try check() { return }
            Thread.sleep(forTimeInterval: 0.3)
        } while Date() < end
        XCTFail("Timed out waiting for \(name)")
    }
    private func pick(_ app: XCUIApplication, filename: String) throws {
        let provider = "Paperview E2E Files"
        let label = String(filename.dropLast(4))
        func visible(_ text: String) -> XCUIElement {
            // File labels can expose either the base name or the full filename.
            app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", text)).allElementsBoundByIndex.first(where: { $0.isHittable })
                ?? app.staticTexts["missing-fixture-picker-control"]
        }
        try until("system Files picker", timeout: 15) {
            visible(label).exists || visible(filename).exists || visible(provider).exists || visible("On My iPad").exists || visible("Browse").exists
        }
        if !visible(label).exists && !visible(filename).exists {
            if !visible(provider).exists {
                if !visible("On My iPad").exists { visible("Browse").tap() }
                XCTAssertTrue(visible("On My iPad").waitForExistence(timeout: 8)); visible("On My iPad").tap()
            }
            XCTAssertTrue(visible(provider).waitForExistence(timeout: 10)); visible(provider).tap()
        }
        try until("synthetic PDF in Files", timeout: 10) { visible(label).exists || visible(filename).exists }
        snap("system-picker-" + label)
        let fileCell = app.cells[label + ", pdf"].firstMatch
        XCTAssertTrue(fileCell.waitForExistence(timeout: 5))
        fileCell.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.32)).tap()
        let open = app.buttons["Open"].firstMatch
        try until("Files selection is confirmed", timeout: 12) {
            if !fileCell.exists { return true }
            if open.exists && open.isEnabled && open.isHittable { open.tap(); return true }
            return false
        }
        try until("Files picker dismisses after selection", timeout: 12) { !fileCell.exists }
    }
    private func http(_ request: URLRequest) throws -> (Int, Data) {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let finished = expectation(description: "Independent fixture HTTP")
        var result: Result<(Int, Data), Error>?
        session.dataTask(with: request) { bytes, response, error in
            if let error { result = .failure(error) }
            else { result = .success(((response as? HTTPURLResponse)?.statusCode ?? 0, bytes ?? Data())) }
            finished.fulfill()
        }.resume()
        wait(for: [finished], timeout: 9)
        return try XCTUnwrap(result).get()
    }
    private func object(_ bytes: Data) throws -> Object {
        try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? Object)
    }
    private func api(_ path: String, cookies: String = "collaboratorCookies") throws -> (Int, Data) {
        let credentials = try object(Data(contentsOf: URL(fileURLWithPath: setting("CREDENTIALS"))))
        let values = try XCTUnwrap(credentials[cookies] as? [[String: String]])
        var request = URLRequest(url: try XCTUnwrap(URL(string: setting("DIRECT") + "/api/" + path)), timeoutInterval: 5)
        request.setValue(values.compactMap { cookie in
            guard let name = cookie["name"], let value = cookie["value"] else { return nil }
            return name + "=" + value
        }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        return try http(request)
    }
    private func read(_ path: String) throws -> Object {
        let (status, data) = try api(path)
        XCTAssertEqual(status, 200, "Independent GET \(path)")
        return try object(data)
    }
    private func gate(_ action: String) throws -> Object {
        var request = URLRequest(url: try XCTUnwrap(URL(string: setting("CONTROL") + "/" + action)), timeoutInterval: 5)
        request.httpMethod = "POST"
        request.setValue(try String(contentsOfFile: setting("CONTROL_FILE"), encoding: .utf8), forHTTPHeaderField: "X-Paperview-Fixture")
        let (status, data) = try http(request)
        XCTAssertEqual(status, 200, "Fixture gate \(action)")
        return try object(data)
    }
    private func space() throws -> Object { try read("spaces/" + setting("SPACE_ID")) }
    private func papers() throws -> [Object] { try XCTUnwrap(space()["papers"] as? [Object]) }
    private func receipt(_ name: String, _ fields: Object) throws {
        let root = URL(fileURLWithPath: try setting("RECEIPTS"))
        try JSONSerialization.data(withJSONObject: fields, options: [.prettyPrinted, .sortedKeys])
            .write(to: root.appendingPathComponent(name + ".json"), options: .atomic)
    }
    private func hash(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }
    private func source(_ name: String) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: setting("PICKER_FILES")).appendingPathComponent(name + ".pdf"))
    }
    private func verifyBytes(id: String, source name: String) throws -> Object {
        let (status, remote) = try api("papers/\(id)/file")
        let original = try source(name)
        XCTAssertEqual(status, 200); XCTAssertEqual(hash(remote), hash(original)); XCTAssertEqual(remote, original)
        return ["paperID": id, "source": name + ".pdf", "bytes": remote.count, "sha256": hash(remote)]
    }
    private func disconnect() throws {
        XCTAssertEqual(try gate("offline")["online"] as? Bool, false)
        let origin = try XCTUnwrap(URL(string: setting("ORIGIN") + "/api/health"))
        do {
            _ = try http(URLRequest(url: origin, timeoutInterval: 3))
            XCTFail("Space proxy still accepts a connection")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cannotConnectToHost)
        }
        let authority = try XCTUnwrap(URL(string: setting("ACCOUNT_ORIGIN")))
        let (status, _) = try http(URLRequest(url: authority, timeoutInterval: 3))
        XCTAssertEqual(status, 200, "Authority must remain up while Space is disconnected")
    }
    private func addPDF(_ app: XCUIApplication, filename: String) throws {
        button(app, "space.uploads.add").tap()
        let target = app.buttons[try setting("SPACE")].firstMatch
        if target.exists { target.tap() }
        XCTAssertFalse(app.buttons["Other Private Fixture"].exists)
        try pick(app, filename: filename)
        _ = cell(app, filename)
    }
    private func queueNames(_ app: XCUIApplication) -> [String] {
        app.tables["space.uploads"].cells.allElementsBoundByIndex.compactMap { row in
            row.staticTexts.allElementsBoundByIndex.map(\.label).first { $0.hasPrefix("Offline-Fixture-") }
        }
    }
    func testColdOfflineQueueFilesAndLostAcknowledgment() throws {
        try prepare()
        _ = try gate("online"); _ = try gate("reset")
        addTeardownBlock { _ = try? self.gate("release"); _ = try? self.gate("online") }
        let app = XCUIApplication()
        let a = "Offline-Fixture-A", b = "Offline-Fixture-B", names = [a + ".pdf", b + ".pdf"]
        let sid = try setting("SPACE_ID")
        let before = try papers()
        let beforeIDs = try before.map { try XCTUnwrap($0["id"] as? String) }
        try signIn(app)
        _ = cell(app, try setting("SPACE"))
        XCTAssertFalse(app.staticTexts["Other Private Fixture"].exists)
        // Force a real cold start with only the previously validated lease.
        try disconnect()
        app.terminate()
        try launch(app)
        button(app, "space.uploads", timeout: 20).tap()
        try addPDF(app, filename: names[0]); try addPDF(app, filename: names[1])
        XCTAssertEqual(queueNames(app), names)
        snap("cold-offline-two-pdfs-queued")
        XCTAssertEqual(try papers().count, before.count, "Independent client must still see zero newly uploaded PDFs")
        app.terminate()
        try launch(app)
        button(app, "space.uploads", timeout: 20).tap()
        _ = cell(app, names[1])
        XCTAssertEqual(queueNames(app), names, "Pending bytes/order must survive an offline process restart")
        snap("offline-queue-after-process-restart")
        _ = try gate("arm"); _ = try gate("online")
        var lost: Object?
        try until("upstream commit with response withheld", timeout: 45) {
            let events = try XCTUnwrap(gate("events")["events"] as? [Object])
            lost = events.first { $0["event"] as? String == "dropped" }
            return lost != nil
        }
        try disconnect()
        app.terminate()
        let committedID = try XCTUnwrap(lost?["paperID"] as? String)
        let duringLoss = try papers()
        XCTAssertEqual(duringLoss.count, before.count + 1)
        XCTAssertEqual(duringLoss.last?["id"] as? String, committedID)
        let lostReadback = try verifyBytes(id: committedID, source: a)
        try launch(app)
        button(app, "space.uploads", timeout: 20).tap()
        _ = cell(app, names[1])
        XCTAssertEqual(queueNames(app), names, "Missing acknowledgment cannot prematurely delete queued bytes")
        snap("lost-ack-queue-after-process-restart")
        _ = try gate("release"); _ = try gate("online")
        try until("automatic retry and no pending uploads", timeout: 60) {
            app.staticTexts["No pending uploads"].exists
        }
        snap("reconnected-queue-empty")
        let after = try papers()
        let afterIDs = try after.map { try XCTUnwrap($0["id"] as? String) }
        XCTAssertEqual(after.count, before.count + 2)
        XCTAssertEqual(Array(afterIDs.prefix(beforeIDs.count)), beforeIDs)
        XCTAssertEqual(afterIDs[before.count], committedID)
        let secondID = try XCTUnwrap(afterIDs.last)
        let uploaded = try [verifyBytes(id: committedID, source: a), verifyBytes(id: secondID, source: b)]
        let events = try XCTUnwrap(gate("events")["events"] as? [Object])
        let writes = events.filter { ["forwarded", "dropped"].contains($0["event"] as? String ?? "") }
        XCTAssertEqual(writes.compactMap { $0["route"] as? String }, Array(repeating: "offline-papers", count: 3), "Only original, one replay and one second upload reach Space; no legacy fallback")
        XCTAssertEqual(writes.compactMap { $0["paperID"] as? String }, [committedID, committedID, secondID])
        let keys = writes.compactMap { $0["uploadKeySHA256"] as? String }
        XCTAssertEqual(keys.count, 3); XCTAssertEqual(keys[0], keys[1]); XCTAssertNotEqual(keys[0], keys[2])
        let revisions = writes.compactMap { $0["revision"] as? Int }
        XCTAssertEqual(revisions.count, 3); XCTAssertEqual(revisions[0], revisions[1]); XCTAssertEqual(revisions[2], revisions[1] + 1)
        let (guest, _) = try api("spaces/" + sid, cookies: "guestCookies")
        XCTAssertTrue([401, 403, 404].contains(guest), "Paper guest must not have Space access")
        try receipt("offline-queue", ["spaceID": sid, "before": beforeIDs, "after": afterIDs,
            "orderOnEveryColdLaunch": names, "committedBeforeRetry": lostReadback, "uploaded": uploaded, "guestSpaceHTTP": guest, "events": events])
    }
    func testColdOfflinePinnedPaperAndBoardEdits() throws {
        try prepare()
        _ = try gate("online")
        addTeardownBlock { _ = try? self.gate("online") }
        let app = XCUIApplication()
        let sid = try setting("SPACE_ID"), pid = try setting("PAPER")
        let annotation = "Offline text " + String(UUID().uuidString.prefix(8))
        func readyPaper() throws {
            let count = app.descendants(matching: .any)["reader.page-count"].firstMatch
            try until("native PDF renders all four pages") { (count.value as? String)?.hasSuffix(" of 4") == true }
        }
        func library() {
            button(app, "space.offline", timeout: 20).tap()
            XCTAssertTrue(app.tables["offline.library"].waitForExistence(timeout: 10))
        }
        func boardElements() throws -> [Object] {
            let board = try XCTUnwrap(space()["board"] as? Object)
            return try XCTUnwrap(board["elements"] as? [Object])
        }
        func annotations() throws -> [Object] {
            try XCTUnwrap(read("papers/" + pid)["annotations"] as? [Object])
        }
        try signIn(app)
        cell(app, try setting("SPACE")).tap()
        button(app, "board.more").tap()
        button(app, "Save board offline").tap()
        button(app, "board.papers").tap()
        let paper = app.cells["board.paper." + pid]
        XCTAssertTrue(paper.waitForExistence(timeout: 10)); paper.tap()
        try readyPaper()
        button(app, "reader.more").tap()
        button(app, "Keep offline").tap()
        // Return to root (process restart online also verifies persisted pins).
        app.terminate(); try launch(app)
        _ = cell(app, try setting("SPACE"))
        library()
        XCTAssertTrue(app.cells["offline.paper." + pid].waitForExistence(timeout: 10))
        XCTAssertTrue(app.cells["offline.space." + sid].exists)
        snap("online-offline-library-pins")
        let oldBoard = try boardElements(), oldNotes = try annotations()
        try disconnect(); app.terminate(); try launch(app)
        library()
        app.cells["offline.paper." + pid].tap()
        try readyPaper()
        button(app, "reader.tool.text").tap()
        let document = app.descendants(matching: .any)["reader.document"].firstMatch
        document.coordinate(withNormalizedOffset: .init(dx: 0.52, dy: 0.58)).tap()
        let field = app.alerts["Text"].textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8)); field.typeText(annotation)
        app.alerts["Text"].buttons["Save"].tap()
        snap("cold-offline-reader-local-edit")
        XCTAssertEqual(try annotations().count, oldNotes.count)
        button(app, "reader.close").tap()
        app.cells["offline.space." + sid].tap()
        let canvas = app.descendants(matching: .any)["board.canvas"].firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["Offline"].firstMatch.waitForExistence(timeout: 10))
        button(app, "board.tool.rectangle").tap()
        canvas.coordinate(withNormalizedOffset: .init(dx: 0.2, dy: 0.65)).press(forDuration: 0.1, thenDragTo: canvas.coordinate(withNormalizedOffset: .init(dx: 0.4, dy: 0.75)))
        snap("cold-offline-board-local-edit")
        XCTAssertEqual(try boardElements().count, oldBoard.count)
        app.terminate(); try launch(app)
        library()
        XCTAssertTrue(app.cells["offline.space." + sid].waitForExistence(timeout: 10))
        XCTAssertTrue(app.cells["offline.paper." + pid].exists)
        // Both editors remain closed, including across this cold restart, while
        // independently observing automatic replay into the shared backend.
        _ = try gate("online")
        let oldIDs = Set(oldBoard.compactMap { $0["id"] as? String })
        var rectangle: Object?
        try until("offline board edit arrives from durable journal", timeout: 45) {
            rectangle = try boardElements().first {
                $0["kind"] as? String == "rectangle" && !oldIDs.contains($0["id"] as? String ?? "")
            }
            return rectangle != nil
        }
        XCTAssertFalse(app.otherElements["paper.reader"].exists)
        XCTAssertFalse(canvas.exists)
        var note: Object?
        try until("offline annotation arrives from durable journal", timeout: 45) {
            note = try annotations().first { $0["text"] as? String == annotation }
            return note != nil
        }
        XCTAssertEqual(try boardElements().count, oldBoard.count + 1)
        XCTAssertEqual(try annotations().count, oldNotes.count + 1)
        try receipt("offline-pins", ["paperID": pid, "spaceID": sid, "annotation": try XCTUnwrap(note), "rectangle": try XCTUnwrap(rectangle),
            "annotationsBefore": oldNotes.count, "annotationsAfter": try annotations().count,
            "boardElementsBefore": oldBoard.count, "boardElementsAfter": try boardElements().count])
    }
    func testSignedInNonmemberPaperIsDenied() throws {
        try prepare()
        _ = try gate("online")
        let app = XCUIApplication(), other = try setting("OTHER_PAPER")
        try signIn(app)
        app.terminate(); try launch(app, route: "/paper/" + other)
        let status = app.staticTexts["reader.status"]
        XCTAssertEqual(try api("papers/" + other, cookies: "cookies").0, 403)
        try until("real private-paper permission denial") { status.exists && status.label.contains("HTTP 403") }
        XCTAssertFalse(app.buttons["reader.tool.pen"].exists)
        XCTAssertFalse(app.buttons["reader.more"].exists, "Nonmembers cannot pin inaccessible PDFs")
        snap("nonmember-private-paper-denied")
        try receipt("permissions", ["privatePaperHTTP": 403, "editorVisible": false, "pinMenuVisible": false])
    }
    func testRealFilesPickerOnline() throws {
        try prepare()
        _ = try gate("online")
        let app = XCUIApplication()
        try signIn(app)
        cell(app, try setting("SPACE")).tap()
        button(app, "board.papers").tap()
        button(app, "board.papers-add").tap()
        // Existing online Add PDF path; this rehearses the separate Files provider.
        let existing = Set(try papers().compactMap { $0["id"] as? String })
        try pick(app, filename: "Online-Fixture-C.pdf")
        var posted: Object?
        try until("an uploaded PDF visible to collaborator") {
            posted = try papers().first {
                ["Online-Fixture-C", "Online-Fixture-C.pdf"].contains($0["title"] as? String ?? "") && !existing.contains($0["id"] as? String ?? "")
            }
            return posted != nil
        }
        let id = try XCTUnwrap(posted?["id"] as? String)
        try receipt("online-file", verifyBytes(id: id, source: "Online-Fixture-C"))
        snap("online-import-complete")
    }
}
