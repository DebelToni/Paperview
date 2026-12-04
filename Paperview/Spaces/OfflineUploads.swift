import Foundation

@MainActor final class OfflineUploads: NSObject {
    static let changed = Notification.Name("OfflineUploads.changed")
    let api: SpaceAPI
    private let store: OfflineUploadsStore
    private let lease: () -> OfflineAccess.Lease?
    private let revokeLease: () -> Void
    private var accountID: String?
    private var allowed = Set<String>()
    private var generation = 0
    private var task: Task<Void, Never>?
    private(set) var sending: UUID?
    private(set) var issue: String?
    var onChange: (() -> Void)?
    var onUploaded: (() -> Void)?

    convenience init(api: SpaceAPI, storageDirectory: URL) {
        self.init(api: api, storageDirectory: storageDirectory, lease: { OfflineAccess.shared.lease(for: api) }, revokeLease: { OfflineAccess.shared.revoke(api: api) })
    }
    init(api: SpaceAPI, storageDirectory: URL, lease: @escaping () -> OfflineAccess.Lease?, revokeLease: @escaping () -> Void = {}) {
        self.api = api; store = OfflineUploadsStore(directory: storageDirectory)
        self.lease = lease; self.revokeLease = revokeLease
    }
    private var access: OfflineAccess.Lease? {
        guard let accountID, let grant = lease(), grant.accountID == accountID,
              grant.origin == api.origin.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) else { return nil }
        return grant
    }
    var hasAccess: Bool { access != nil }
    var destinations: [SpaceSummary] {
        guard let access, let items = try? store.entries(identity: access.identity) else { return [] }
        let denied = deniedSpaces(in: items, access: access)
        return access.spaces.filter { $0.member && allowed.contains($0.id) && !denied.contains($0.id) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
    func setAccess(accountID: String, spaces: [SpaceSummary]) {
        let ids = Set(spaces.lazy.filter { $0.member && SpaceAPI.validPathID($0.id) }.map(\.id))
        if self.accountID != accountID || allowed != ids {
            generation += 1
            task?.cancel()
        }
        self.accountID = accountID; allowed = ids
        notify()
    }
    func clearAccess() {
        generation += 1
        task?.cancel()
        let changed = accountID != nil || issue != nil
        accountID = nil; allowed = []; issue = nil
        if changed { notify() }
    }
    private func notify() {
        NotificationCenter.default.post(name: Self.changed, object: self)
        onChange?()
    }
    private func authorize(_ spaceID: String) throws -> OfflineAccess.Lease {
        guard let access, allowed.contains(spaceID), access.spaces.contains(where: { $0.id == spaceID && $0.member }) else { throw OfflineUploadError.unavailable }
        return access
    }
    private func permits(_ item: OfflineUpload, access: OfflineAccess.Lease) -> Bool {
        allowed.contains(item.spaceID) && access.spaces.contains { $0.id == item.spaceID && $0.member }
    }
    private func deniedSpaces(in items: [OfflineUpload], access: OfflineAccess.Lease) -> Set<String> {
        Set(items.lazy.filter { item in item.deniedAt.map { $0 >= access.validated } ?? false }.map(\.spaceID))
    }
    private func authorizeStaging(_ spaceID: String) throws -> OfflineAccess.Lease {
        let grant = try authorize(spaceID)
        let items = try store.entries(identity: grant.identity)
        guard !deniedSpaces(in: items, access: grant).contains(spaceID) else { throw OfflineUploadError.destinationDenied }
        return grant
    }
    func pending() throws -> (files: [OfflineUpload], unavailable: Int) {
        guard let access else { return ([], 0) }
        let all = try store.entries(identity: access.identity)
        let denied = deniedSpaces(in: all, access: access)
        let visible = all.filter { permits($0, access: access) && !denied.contains($0.spaceID) }
        return (visible, all.count - visible.count)
    }
    func enqueue(spaceID: String, data: Data, filename: String) async throws {
        try Task.checkCancellation()
        let grant = try authorizeStaging(spaceID)
        try store.stage(identity: grant.identity, spaceID: spaceID, data: data, filename: filename)
        issue = nil
        notify()
        drain()
    }
    func enqueue(spaceID: String, pickedURL: URL) async throws {
        _ = try authorizeStaging(spaceID)
        let version = generation
        let data = try await OfflineUploadsStore.pickedBytes(pickedURL)
        guard version == generation else { throw OfflineUploadError.unavailable }
        try await enqueue(spaceID: spaceID, data: data, filename: pickedURL.lastPathComponent)
    }
    func canPreview(_ item: OfflineUpload) -> Bool {
        guard let access, let entries = try? store.entries(identity: access.identity), permits(item, access: access) else { return false }
        return entries.contains { $0.id == item.id } && !deniedSpaces(in: entries, access: access).contains(item.spaceID)
    }
    func preview(_ item: OfflineUpload) async throws -> Data {
        let grant = try authorize(item.spaceID)
        guard canPreview(item) else { throw OfflineUploadError.settled }
        let data = try await store.data(for: item, identity: grant.identity)
        guard canPreview(item), access?.identity == grant.identity else { throw OfflineUploadError.unavailable }
        return data
    }
    func remove(_ item: OfflineUpload) throws {
        let grant = try authorize(item.spaceID)
        guard sending != item.id, canPreview(item) else { throw OfflineUploadError.settled }
        try store.remove(item, identity: grant.identity)
        issue = nil
        notify()
    }

    @discardableResult func drain(retryRejected: Bool = false) -> Task<Void, Never>? {
        guard task == nil else { return task }
        guard let access else { return nil }
        let eligible: [OfflineUpload]
        do {
            eligible = try store.entries(identity: access.identity).filter { permits($0, access: access) && ($0.status.automaticallyRetries || (retryRejected && $0.status == .rejected)) }
        } catch {
            if issue == nil { issue = OfflineUploadError.damaged.localizedDescription; notify() }
            return nil
        }
        guard !eligible.isEmpty else { return nil }
        let version = generation
        let work = Task { [weak self] in await self?.send(eligible, grant: access, version: version) ?? () }
        task = work
        return work
    }
    private func send(_ eligible: [OfflineUpload], grant: OfflineAccess.Lease, version: Int) async {
        defer { sending = nil; task = nil; notify() }
        var deniedThisPass = Set<String>()
        for var item in eligible where !deniedThisPass.contains(item.spaceID) {
            let checkAccess: @MainActor () throws -> Void = { [self, spaceID = item.spaceID] in
                try Task.checkCancellation()
                guard generation == version, try authorize(spaceID).identity == grant.identity else { throw OfflineUploadError.unavailable }
            }
            do { try checkAccess() } catch { return }
            // A user could remove an item while a preceding item was uploading.
            guard ((try? store.entries(identity: grant.identity)) ?? []).contains(where: { $0.id == item.id }) else { continue }
            sending = item.id
            notify()
            let data: Data
            do { data = try await store.data(for: item, identity: grant.identity) }
            catch {
                guard !Task.isCancelled, generation == version, (try? checkAccess()) != nil else { return }
                item.status = .damaged
                guard record(item, grant: grant) else { return }
                continue
            }
            do {
                _ = try await api.uploadQueuedPDF(id: item.spaceID, accountID: grant.accountID, key: item.id, data: data, filename: item.filename, checkAccess: checkAccess)
                // If authorization changed during POST, keep the same key for the next authorized attempt.
                try checkAccess()
                do { try store.remove(item, identity: grant.identity) }
                catch { issue = "Upload received by Space, but the local queue could not be updated."; return }
                issue = nil
                onUploaded?()
            } catch {
                guard !Task.isCancelled, generation == version else { return }
                switch error {
                case OfflineUploadError.accountDenied, PaperError.http(401, _):
                    // /me can bind a different owner before failing the expected
                    // account check, so lease lookup may already return nil.
                    revokeLease(); clearAccess()
                    issue = OfflineUploadError.accountDenied.localizedDescription
                    return
                default: break
                }
                guard (try? checkAccess()) != nil else { return }
                var notifyAfterRecord = false
                switch error {
                case OfflineUploadError.destinationDenied, PaperError.http(403, _):
                    item.status = .denied
                    item.deniedAt = Date()
                    deniedThisPass.insert(item.spaceID)
                    notifyAfterRecord = true
                case PaperError.http(404, _), PaperError.http(405, _): item.status = .unsupported
                case PaperError.http(410, _):
                    item.status = .removedOnServer
                    item.deniedAt = nil
                case PaperError.http(400, _), PaperError.http(409, _), PaperError.http(422, _): item.status = .rejected
                default: item.status = SpaceConnection.isUnavailable(error) ? .offline : .failed
                }
                guard record(item, grant: grant) else { return }
                if notifyAfterRecord { notify() }
                if item.status == .offline { return }
            }
        }
    }
    private func record(_ item: OfflineUpload, grant: OfflineAccess.Lease) -> Bool {
        do { try store.update(item, identity: grant.identity); return true }
        catch { issue = "Could not update the local upload queue."; return false }
    }
}
