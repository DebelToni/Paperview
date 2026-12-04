import Foundation
import CryptoKit
import UIKit

/// Local access to explicitly downloaded member content. This never authorizes a Space request.
/// A lease is issued only after both /me and the member listing succeed for the same native session.
@MainActor enum OfflineAccess {
    static let denied = Notification.Name("OfflineAccess.accountDenied")
    static let lifetime: TimeInterval = 24 * 60 * 60
    struct Lease: Codable {
        let origin: String
        let accountID: String
        let sessionDigest: String
        let validated: Date
        let expires: Date
        let spaces: [SpaceSummary]
        var identity: String { origin + "\naccount:" + accountID }
    }
    static let shared = LeaseStore(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("OfflineAccess", isDirectory: true))
    static func revocationIdentity(api: SpaceAPI) -> String? { shared.revocationIdentity(for: api) }
    static func current(api: SpaceAPI) -> String? { shared.lease(for: api)?.identity }
    static func permits(api: SpaceAPI, spaceID: String) -> Bool { shared.lease(for: api)?.spaces.contains { $0.id == spaceID } == true }
}

@MainActor final class LeaseStore {
    private let directory: URL
    private let now: () -> Date
    private var memory: [String: OfflineAccess.Lease] = [:]
    // WebKit can replace the cookie while an earlier native request is still in flight.
    // A response for that immutable API instance cannot issue or revoke the new session's lease.
    private var activeSessions: [String: String] = [:]
    func activate(api: SpaceAPI) {
        let site = origin(api), token = cookieDigest(api)
        if let prior = read(site), prior.sessionDigest != token { remove(site) }
        activeSessions[site] = token
    }
    private func cookieDigest(_ api: SpaceAPI) -> String { api.offlineSessionCookie.map { digest($0.value) } ?? "" }
    private func isCurrent(_ api: SpaceAPI) -> Bool { activeSessions[origin(api)].map { $0 == cookieDigest(api) } ?? true }
    // Never resurrect a revoked lease from disk if protection temporarily prevents its deletion.
    private var revoked = Set<String>()
    init(directory: URL, now: @escaping () -> Date = Date.init) { self.directory = directory; self.now = now }
    private func origin(_ api: SpaceAPI) -> String { api.origin.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
    private func digest(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    private func file(_ site: String) -> URL { directory.appendingPathComponent(digest(site) + ".json") }
    private func blockedKey(_ site: String) -> String { "OfflineAccess.blocked." + digest(directory.path + "\n" + site) }
    private func read(_ site: String) -> OfflineAccess.Lease? {
        guard !revoked.contains(site), UIApplication.shared.isProtectedDataAvailable else { return nil }
        if let value = memory[site] { return value }
        let url = file(site)
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 2 * 1024 * 1024,
              let data = try? Data(contentsOf: url), let value = try? JSONDecoder().decode(OfflineAccess.Lease.self, from: data), value.origin == site else { return nil }
        memory[site] = value; return value
    }
    func revocationIdentity(for api: SpaceAPI) -> String? {
        guard isCurrent(api), let cookie = api.offlineSessionCookie, let value = read(origin(api)), value.sessionDigest == digest(cookie.value),
              !api.storageIdentity.contains("\n") || api.storageIdentity == value.identity else { return nil }
        return value.identity
    }
    func lease(for api: SpaceAPI) -> OfflineAccess.Lease? {
        let site = origin(api), timestamp = now()
        guard isCurrent(api), !UserDefaults.standard.bool(forKey: blockedKey(site)), let cookie = api.offlineSessionCookie, let value = read(site), value.sessionDigest == digest(cookie.value),
              value.validated <= timestamp, timestamp < value.expires, value.expires.timeIntervalSince(value.validated) <= OfflineAccess.lifetime,
              !api.storageIdentity.contains("\n") || api.storageIdentity == value.identity else { return nil }
        return value
    }
    func record(api: SpaceAPI, user: SpaceIdentity, listing: SpaceListing) throws {
        let site = origin(api)
        guard isCurrent(api) else { throw PaperError.unauthorized }
        guard user.approved, SpaceAPI.validPathID(user.id), api.storageIdentity == site + "\naccount:" + user.id,
              let cookie = api.offlineSessionCookie, let end = cookie.expiresDate else { revoke(api: api); return }
        let timestamp = now(), members = listing.spaces.filter(\.member)
        let value = OfflineAccess.Lease(origin: site, accountID: user.id, sessionDigest: digest(cookie.value), validated: timestamp,
            expires: min(end, timestamp.addingTimeInterval(OfflineAccess.lifetime)), spaces: members)
        guard value.expires > timestamp else { revoke(api: api); return }
        // Remove older grants and downloads before exposing a changed session or membership list.
        if let prior = read(site) {
            if prior.sessionDigest != value.sessionDigest || prior.identity != value.identity {
                OfflineLibrary.shared.purgeAccount(identity: prior.identity)
            } else {
                let allowed = Set(members.map(\.id))
                for space in prior.spaces where !allowed.contains(space.id) { OfflineLibrary.shared.purgeSpace(identity: prior.identity, spaceID: space.id) }
            }
        }
        let data = try JSONEncoder().encode(value)
        do {
            guard data.count <= 2 * 1024 * 1024 else { throw PaperError.oversized }
            var folder = directory
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
            var attributes = URLResourceValues(); attributes.isExcludedFromBackup = true; try folder.setResourceValues(attributes)
            try data.write(to: file(site), options: [.atomic, .completeFileProtection])
            revoked.remove(site); memory[site] = value
            UserDefaults.standard.removeObject(forKey: blockedKey(site))
        } catch { suspend(api: api); throw error }
    }
    /// A service outage or local storage failure is not a revocation. Keep downloads until validation succeeds.
    func suspend(api: SpaceAPI) {
        guard isCurrent(api) else { return }
        UserDefaults.standard.set(true, forKey: blockedKey(origin(api)))
    }
    /// Use only for positive account denials. Resource-level denials are handled by each session.
    func denyAccount(api: SpaceAPI) {
        guard isCurrent(api), api.offlineSessionCookie != nil else { return }
        revoke(api: api)
        NotificationCenter.default.post(name: OfflineAccess.denied, object: nil, userInfo: ["api": api])
    }
    func revoke(api: SpaceAPI) {
        guard isCurrent(api) else { return }; remove(origin(api))
    }
    private func remove(_ site: String) {
        UserDefaults.standard.set(true, forKey: blockedKey(site))
        if let prior = read(site) { OfflineLibrary.shared.purgeAccount(identity: prior.identity) }
        revoked.insert(site); memory[site] = nil
        try? FileManager.default.removeItem(at: file(site))
    }
}
