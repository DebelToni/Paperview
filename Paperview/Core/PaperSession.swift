import Foundation
import CryptoKit

@MainActor final class PaperSession {
    let api: any PaperService
    let paperID: String
    private(set) var metadata: PaperMetadata?
    private(set) var annotations: [PaperAnnotation] = []
    private(set) var conflicts: [AnnotationConflict] = []
    private(set) var status = "Not opened"
    private(set) var connectionUnavailable = false
    var onChange: (() -> Void)?
    private struct Delta: Codable, Equatable { var original: PaperAnnotation?; var local: PaperAnnotation? }
    private struct Archive: Codable { var annotation: PaperAnnotation; var data: Data }
    // The PUT has no server receipt or idempotency key. Record which intents
    // must survive until this revision can no longer accept that PUT.
    private struct Submission: Codable, Equatable {
        let revision: Int
        let ids: Set<String>
    }
    private struct Journal: Codable {
        var version = 4
        var ownerIdentity: String
        var pending: [String: Delta] = [:]
        var order: [String] = []
        var archives: [String: Archive] = [:]
        var submission: Submission? // Absent in older v4 journals.
    }
    private var journal = Journal(ownerIdentity: "")
    private let storageDirectory: URL
    private let library: OfflineLibrary
    private let offlineAPI: SpaceAPI?
    private var loadedPDF: Data?
    private var lastPinRefresh: Date?
    private(set) var openedOffline = false
    var canEdit: Bool { authorized && !denied && metadata?.canEdit == true && (file != nil || metadata?.guest == true) }
    var viewportOwner: String? {
        guard authorized, let ownerIdentity else { return nil }
        if openedOffline, let offlineAPI, library.accountIdentity(api: offlineAPI) != ownerIdentity { return nil }
        return ownerIdentity
    }
    var canPin: Bool { offlineAPI != nil && metadata?.canEdit == true && metadata?.guest == false && !connectionUnavailable }
    var isPinned: Bool { offlineAPI.map { library.contains(api: $0, kind: .paper, id: paperID) } ?? false }
    private var file: URL?
    private var activeSelfID: String?
    private var ownerIdentity: String?
    private var generation = 0
    private var busy = false
    private var authorized = false
    private var denied = false
    init(api: any PaperService, paperID: String, storageDirectory: URL, library: OfflineLibrary? = nil, offlineAPI: SpaceAPI? = nil) {
        self.api = api; self.paperID = paperID
        self.storageDirectory = storageDirectory; self.library = library ?? .shared
        self.offlineAPI = offlineAPI ?? api as? SpaceAPI
    }
    func open() async throws -> Data {
        guard !busy else { throw PaperError.invalidResponse }
        let ticket = generation
        busy = true; defer { busy = false }
        if let service = api as? SpaceAPI, !(await OfflineEditSync.claimEditor(api: service, kind: .paper, id: paperID, owner: self)) {
            throw PaperError.invalidResponse
        }
        try check(ticket)
        let priorPinOwner = offlineAPI.flatMap { library.revocationIdentity(api: $0) }
        var onlineMetadata: PaperMetadata?
        do {
            let remote = try await api.metadata(paperID: paperID)
            try check(ticket)
            try validateRemote(remote)
            if remote.guest || !remote.canEdit {
                // A public/guest downgrade is a denial of the previous member grant, even if the PDF request drops.
                invalidatePin(priorOwner: priorPinOwner)
                if metadata?.canEdit == true, metadata?.guest == false { invalidateAccess(); throw PaperError.unauthorized }
            }
            onlineMetadata = remote
            let data = try await api.pdf(paperID: paperID)
            try check(ticket)
            try activate(remote, identity: api.storageIdentity, data: data, offline: false)
            refreshPin(force: true)
            updateStatus(); onChange?(); return data
        } catch {
            if ticket == generation && !Task.isCancelled && !denied && SpaceConnection.isUnavailable(error),
               onlineMetadata.map({ $0.canEdit && !$0.guest }) ?? true, let offlineAPI,
               let identity = library.accountIdentity(api: offlineAPI), ownerIdentity == nil || ownerIdentity == identity {
                do {
                    if let cached = try library.paper(api: offlineAPI, id: paperID) {
                        if let onlineMetadata {
                            guard onlineMetadata.paper.spaceID == cached.metadata.paper.spaceID,
                                  onlineMetadata.selfID == cached.metadata.selfID,
                                  onlineMetadata.revision >= cached.metadata.revision else { throw PaperError.unauthorized }
                        }
                        try activate(onlineMetadata ?? cached.metadata, identity: identity, data: cached.pdf, offline: true)
                        if onlineMetadata != nil { refreshPin(force: true) }
                        updateStatus(); onChange?(); return cached.pdf
                    }
                } catch { if ticket == generation { fail(error, priorPinOwner: priorPinOwner) }; throw error }
            }
            if ticket == generation { fail(error, priorPinOwner: priorPinOwner) }; throw error
        }
    }
    private func validateRemote(_ remote: PaperMetadata) throws {
        guard remote.paper.id == paperID, Set(remote.annotations.map(\.id)).count == remote.annotations.count else { throw PaperError.invalidResponse }
        guard metadata == nil || (metadata?.paper.spaceID == remote.paper.spaceID && metadata?.selfID == remote.selfID) else { throw PaperError.unauthorized }
        if let metadata, remote.revision < metadata.revision { throw PaperError.invalidResponse }
    }
    private func activate(_ remote: PaperMetadata, identity: String, data: Data, offline: Bool) throws {
        try validateRemote(remote)
        guard ownerIdentity == nil || ownerIdentity == identity else { throw PaperError.unauthorized }
        let journalFile = journalURL(identity)
        var loaded = Journal(ownerIdentity: identity)
        let durable = !offline || offlineAPI.map { library.accountIdentity(api: $0) == identity } == true
        if durable, FileManager.default.fileExists(atPath: journalFile.path) {
            loaded = try loadJournal(journalFile, identity: identity)
        }
        file = durable ? journalFile : nil; journal = loaded
        ownerIdentity = identity; activeSelfID = remote.selfID
        authorized = true; denied = false; openedOffline = offline; connectionUnavailable = offline
        loadedPDF = data
        // The server metadata may be older than a draft that was synced after this pin was last saved.
        if offline { metadata = remote; rebuild() }
        else { try merge(remote) }
    }
    func journalURL(_ identity: String) -> URL {
        let name = SHA256.hash(data: Data((identity + "|" + paperID).utf8)).map { String(format: "%02x", $0) }.joined()
        return storageDirectory.appendingPathComponent(name + ".json")
    }
    private func loadJournal(_ file: URL, identity: String) throws -> Journal {
        let loaded: Journal
        do { loaded = try JSONDecoder().decode(Journal.self, from: ProtectedLocalFiles.read(file, limit: ProtectedLocalFiles.journalLimit)) }
        catch { throw PaperError.corruptJournal }
        guard loaded.version == 4, loaded.ownerIdentity == identity, Set(loaded.order).count == loaded.order.count,
              Set(loaded.pending.keys).isSubset(of: Set(loaded.order)), loaded.pending.allSatisfy({ key, value in
                  (value.original == nil || value.original?.id == key) && (value.local == nil || value.local?.id == key)
              }) else { throw PaperError.corruptJournal }
        if let submission = loaded.submission {
            guard submission.revision >= 0, !submission.ids.isEmpty,
                  submission.ids.isSubset(of: Set(loaded.pending.keys)) else { throw PaperError.corruptJournal }
        }
        return loaded
    }
    func syncClosedPin(_ scope: OfflineEditSync.Scope) async throws -> OfflineEditSync.Result {
        try scope.check()
        let url = journalURL(scope.identity)
        let draft: Journal
        do { draft = try loadJournal(url, identity: scope.identity) }
        catch PaperError.corruptJournal { return .settled }
        guard !draft.pending.isEmpty || draft.submission != nil else { return .settled }
        guard try await scope.api.identity() != nil else { throw PaperError.unauthorized }
        try scope.check()
        guard api.storageIdentity == scope.identity else { throw PaperError.unauthorized }
        file = url; journal = draft; ownerIdentity = scope.identity
        try await synchronize(ticket: generation, scope: scope)
        try scope.check()
        // Refresh the pin using its local PDF only. Never fetch the original for a journal sync.
        if let metadata, let cached = try? library.paper(api: scope.api, id: paperID),
           metadata.revision >= cached.metadata.revision {
            try? library.savePaper(api: scope.api, metadata: metadata, pdf: cached.pdf)
        }
        let blocked = Set(conflicts.map(\.id))
        return journal.submission == nil && blocked.isSuperset(of: journal.pending.keys) ? .settled : .retry
    }
    private func write(_ value: Journal) throws {
        guard let file, let ownerIdentity, value.ownerIdentity == ownerIdentity else { throw PaperError.unauthorized }
        if openedOffline {
            guard let offlineAPI, library.accountIdentity(api: offlineAPI) == ownerIdentity,
                  library.isAvailable(api: offlineAPI, kind: .paper, id: paperID) else { throw PaperError.unauthorized }
        } else {
            guard api.storageIdentity == ownerIdentity else { throw PaperError.unauthorized }
        }
        try ProtectedLocalFiles.write(JSONEncoder().encode(value), to: file, limit: ProtectedLocalFiles.journalLimit)
    }
    private func writable() -> Bool {
        recheckAccess()
        return canEdit
    }
    func persist() throws {
        guard writable() else {
            if authorized && !canEdit { return }
            throw PaperError.unauthorized
        }
        try write(journal)
    }
    func edit(_ value: PaperAnnotation?, id: String) throws {
        let base: PaperAnnotation?
        if let existing = journal.pending[id] { base = existing.original }
        else { base = metadata?.annotations.first(where: { $0.id == id }) }
        try edit([AnnotationEdit(id: id, original: base, value: value)])
    }
    func edit(_ edits: [AnnotationEdit]) throws {
        guard writable() else { throw PaperError.unauthorized }
        guard Set(edits.map(\.id)).count == edits.count else { throw PaperError.invalidResponse }
        var next = journal
        for edit in edits {
            guard !edit.id.isEmpty, edit.id.count <= 200,
                  edit.original == nil || edit.original?.id == edit.id,
                  edit.value == nil || edit.value?.id == edit.id,
                  edit.native == nil || edit.value != nil else { throw PaperError.invalidResponse }
            if let value = edit.value { try validate(value) }
            if !next.order.contains(edit.id) { next.order.append(edit.id) }
            // A captured original for a later edit must not erase the existing
            // merge base (including nil for a locally created annotation).
            let original: PaperAnnotation?
            if let pending = next.pending[edit.id] { original = pending.original }
            else { original = edit.original }
            if next.submission?.ids.contains(edit.id) != true, edit.value == original,
               edit.value == metadata?.annotations.first(where: { $0.id == edit.id }) {
                next.pending.removeValue(forKey: edit.id)
            } else { next.pending[edit.id] = Delta(original: original, local: edit.value) }
            if let data = edit.native, let value = edit.value {
                next.archives[edit.id] = Archive(annotation: value, data: data)
            }
        }
        var values = Dictionary(uniqueKeysWithValues: (metadata?.annotations ?? []).map { ($0.id, $0) })
        for (id, delta) in next.pending { values[id] = delta.local }
        guard values.count <= 10000, next.pending.count <= 10000 else { throw PaperError.oversized }
        guard try JSONEncoder().encode(Array(values.values)).count <= 25 * 1024 * 1024 - 1024 else { throw PaperError.oversized }
        next.order.removeAll { next.pending[$0] == nil }
        try write(next); journal = next
        rebuild(); updateStatus(); onChange?()
    }
    private func validate(_ value: PaperAnnotation) throws {
        func unit(_ x: Double) -> Bool { x.isFinite && (0...1).contains(x) }
        guard (1...10000).contains(value.page),
              value.color.range(of: "^#(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{4}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$", options: .regularExpression) != nil,
              value.points == nil || (value.points!.count <= 20000 && value.points!.allSatisfy { $0.count == 2 && $0.allSatisfy(unit) }),
              value.x == nil || unit(value.x!), value.y == nil || unit(value.y!),
              value.size == nil || (value.size!.isFinite && value.size! > 0 && value.size! <= 200),
              (value.text?.unicodeScalars.count ?? 0) <= 10000,
              value.type == .text ? (value.x != nil && value.y != nil && value.text != nil) : !(value.points?.isEmpty ?? true)
        else { throw PaperError.invalidResponse }
    }
    private func updateStatus() {
        if connectionUnavailable {
            status = (openedOffline ? "Offline" : SpaceConnection.unavailableMessage) + (journal.pending.isEmpty ? "" : "; edits saved on this device")
        } else {
            status = !canEdit ? "Read only" : (!conflicts.isEmpty ? "Conflicting annotations need a choice" : (journal.pending.isEmpty ? "Saved" : "Pending edits"))
        }
    }
    private func check(_ ticket: Int) throws {
        try Task.checkCancellation()
        guard ticket == generation else { throw PaperError.unauthorized }
        if let ownerIdentity, !openedOffline, ownerIdentity != api.storageIdentity { throw PaperError.unauthorized }
        if openedOffline, let offlineAPI, library.accountIdentity(api: offlineAPI) != ownerIdentity { throw PaperError.unauthorized }
    }
    func recheckAccess() {
        guard authorized, let offlineAPI, openedOffline else { return }
        if library.accountIdentity(api: offlineAPI) != ownerIdentity ||
            !library.isAvailable(api: offlineAPI, kind: .paper, id: paperID) { invalidateAccess() }
    }
    func invalidateAccess() {
        generation += 1; denied = true; authorized = false; connectionUnavailable = false; openedOffline = false
        metadata = nil; annotations = []; conflicts = []; loadedPDF = nil; file = nil
        journal = Journal(ownerIdentity: ""); activeSelfID = nil; ownerIdentity = nil
        status = "Paper access is no longer authorized"; onChange?()
    }
    private func invalidatePin(priorOwner: String? = nil) {
        if let priorOwner { library.invalidate(identity: priorOwner, kind: .paper, id: paperID) }
        else if let offlineAPI { library.invalidate(api: offlineAPI, kind: .paper, id: paperID) }
    }
    func handleServerError(_ error: Error) {
        if (error as? PaperError)?.deniesAccess == true { fail(error) }
    }
    private func refreshPin(force: Bool) {
        guard let offlineAPI, let metadata, metadata.canEdit, !metadata.guest, let loadedPDF, isPinned,
              force || Date().timeIntervalSince(lastPinRefresh ?? .distantPast) >= 300 else { return }
        do { try library.savePaper(api: offlineAPI, metadata: metadata, pdf: loadedPDF); lastPinRefresh = Date() }
        catch { /* The previous pin stays intact; it expires on its own. */ }
    }
    func pin(validatePDF: (Data) -> Bool) async throws {
        guard let offlineAPI, canPin else { throw PaperError.unauthorized }
        let ticket = generation, removalGeneration = library.removalGeneration
        let priorPinOwner = library.revocationIdentity(api: offlineAPI)
        do {
            // Space's paper metadata grants edit access only to a member or the narrow PDF guest grant.
            let member = try checkedMember(try await api.metadata(paperID: paperID), ticket: ticket)
            if library.accountIdentity(api: offlineAPI) == nil || !library.allows(api: offlineAPI, spaceID: member.paper.spaceID) {
                guard api is SpaceAPI, let user = try await offlineAPI.identity() else { throw PaperError.unauthorized }
                let listing = try await offlineAPI.listing()
                try check(ticket)
                guard listing.spaces.contains(where: { $0.id == member.paper.spaceID && $0.member }) else { throw PaperError.unauthorized }
                try OfflineAccess.shared.record(api: offlineAPI, user: user, listing: listing)
            }
            let data = try await api.pdf(paperID: paperID)
            try check(ticket)
            guard validatePDF(data) else { throw PaperError.invalidResponse }
            let remote = try checkedMember(try await api.metadata(paperID: paperID), ticket: ticket)
            guard member.paper.spaceID == remote.paper.spaceID, member.selfID == remote.selfID,
                  library.removalGeneration == removalGeneration else { throw PaperError.invalidResponse }
            try library.savePaper(api: offlineAPI, metadata: remote, pdf: data, create: true)
            lastPinRefresh = Date(); onChange?()
        } catch {
            if ticket == generation, (error as? PaperError)?.deniesAccess == true { fail(error, priorPinOwner: priorPinOwner) }
            throw error
        }
    }
    private func checkedMember(_ remote: PaperMetadata, ticket: Int) throws -> PaperMetadata {
        try check(ticket); try validateRemote(remote)
        guard remote.canEdit, !remote.guest else { throw PaperError.unauthorized }
        return remote
    }
    func unpin() throws {
        guard let offlineAPI else { return }
        try library.unpin(api: offlineAPI, kind: .paper, id: paperID)
        recheckAccess(); onChange?()
    }
    private func applying(_ pending: [String: Delta], to base: [PaperAnnotation]) -> [PaperAnnotation] {
        let existing = Set(base.map(\.id))
        var result = base.compactMap { value in
            if let delta = pending[value.id] { return delta.local }
            return value
        }
        for id in journal.order where !existing.contains(id) {
            if let value = pending[id]?.local { result.append(value) }
        }
        return result
    }
    private func rebuild() {
        guard let metadata else { return }
        annotations = applying(journal.pending, to: metadata.annotations)
        conflicts = journal.pending.compactMap { id, delta in
            let remote = metadata.annotations.first { $0.id == id }
            return remote != delta.original && remote != delta.local ? AnnotationConflict(id: id, local: delta.local, remote: remote, original: delta.original) : nil
        }.sorted { $0.id < $1.id }
    }
    private func merge(_ remote: PaperMetadata) throws {
        try validateRemote(remote)
        guard remote.selfID == activeSelfID, api.storageIdentity == ownerIdentity else { throw PaperError.unauthorized }
        let values = Dictionary(uniqueKeysWithValues: remote.annotations.map { ($0.id, $0) })
        var next = journal
        if let submission = next.submission {
            guard remote.revision >= submission.revision else { throw PaperError.invalidResponse }
            // An advanced revision fences out the old PUT. It does not prove
            // who wrote the observed values: keep the original bases so any
            // divergent result requires an explicit choice.
            if remote.revision > submission.revision { next.submission = nil }
        }
        for (id, delta) in next.pending where next.submission?.ids.contains(id) != true && values[id] == delta.local {
            next.pending.removeValue(forKey: id)
        }
        next.order.removeAll { next.pending[$0] == nil }
        if metadata == nil || next.pending != journal.pending || next.submission != journal.submission { try write(next) }
        journal = next; metadata = remote; rebuild()
    }
    func resolve(id: String, keepMine: Bool) throws {
        guard writable(), !openedOffline else { throw PaperError.unauthorized }
        guard let conflict = conflicts.first(where: { $0.id == id }) else { return }
        var next = journal
        if keepMine { next.pending[id] = Delta(original: conflict.remote, local: conflict.local) }
        else { next.pending.removeValue(forKey: id) }
        try write(next); journal = next; rebuild(); updateStatus(); onChange?()
    }
    func refresh() async {
        recheckAccess()
        guard authorized, !denied, !busy else { return }
        let ticket = generation
        let priorPinOwner = offlineAPI.flatMap { library.revocationIdentity(api: $0) }
        busy = true; defer { busy = false; onChange?() }
        do { try await synchronize(ticket: ticket) }
        catch { if ticket == generation && !Task.isCancelled { fail(error, priorPinOwner: priorPinOwner) } }
    }
    private func synchronize(ticket: Int, scope: OfflineEditSync.Scope? = nil) async throws {
        for attempt in 0..<3 {
                let fetched = try await api.metadata(paperID: paperID)
                try scope?.check()
                try check(ticket)
                if let scope {
                    guard fetched.paper.spaceID == scope.entry.spaceID, fetched.canEdit, !fetched.guest else { throw PaperError.unauthorized }
                    if metadata == nil { activeSelfID = fetched.selfID }
                }
                if metadata?.canEdit == true, metadata?.guest == false, (!fetched.canEdit || fetched.guest) { throw PaperError.unauthorized }
                let updatePin = connectionUnavailable || metadata?.revision != fetched.revision
                try merge(fetched)
                openedOffline = false; connectionUnavailable = false
                refreshPin(force: updatePin)
                guard scope != nil || canEdit else {
                    status = journal.pending.isEmpty ? "Read only" : "Read only; pending edits retained"
                    return
                }
                let blocked = Set(conflicts.map(\.id))
                let submitted = journal.pending.filter { !blocked.contains($0.key) }
                guard !submitted.isEmpty, var remote = metadata else {
                    status = conflicts.isEmpty ? "Saved" : "Conflicting annotations need a choice"; return
                }
                let sent = applying(submitted, to: remote.annotations)
                let priorSubmission = journal.submission
                var pending = journal
                // Even if all these deltas are now no-ops, a revision-checked
                // PUT prevents an earlier request at this revision from landing later.
                pending.submission = Submission(revision: remote.revision, ids: Set(submitted.keys).union(priorSubmission?.ids ?? []))
                try write(pending); journal = pending
                do {
                    let revision = try await api.save(paperID: paperID, revision: remote.revision, annotations: sent)
                    try scope?.check()
                    try check(ticket)
                    guard revision > remote.revision else { throw PaperError.invalidResponse }
                    var next = journal
                    next.submission = nil
                    for (id, delta) in submitted {
                        if let newer = next.pending[id], newer.local != delta.local {
                            next.pending[id] = Delta(original: delta.local, local: newer.local)
                        } else { next.pending.removeValue(forKey: id) }
                    }
                    next.order = next.order.filter { next.pending[$0] != nil }
                    try write(next); journal = next
                    remote.revision = revision; remote.annotations = sent; metadata = remote; rebuild()
                    refreshPin(force: true)
                    updateStatus(); return
                } catch PaperError.http(409, _) {
                    try scope?.check()
                    try check(ticket)
                    // This attempt was rejected. An earlier uncertain PUT may
                    // still be the reason this attempt lost the revision race.
                    var next = journal; next.submission = priorSubmission
                    try write(next); journal = next
                    if attempt == 2 { status = "Space is changing; pending edits retained" }
                }
        }
    }
    func flush() async { await refresh() }
    private func fail(_ error: Error, priorPinOwner: String? = nil) {
        if (error as? PaperError)?.deniesAccess == true {
            invalidatePin(priorOwner: priorPinOwner); invalidateAccess(); return
        }
        connectionUnavailable = SpaceConnection.isUnavailable(error)
        if connectionUnavailable { updateStatus() } else { status = error.localizedDescription }
        onChange?()
    }
    func saveNativeStroke(_ data: Data, annotation: PaperAnnotation) throws {
        guard writable(), annotations.contains(annotation) else { throw PaperError.unauthorized }
        var next = journal; next.archives[annotation.id] = Archive(annotation: annotation, data: data)
        try write(next); journal = next
    }
    func nativeStroke(for annotation: PaperAnnotation) -> Data? {
        guard authorized, !denied, annotations.contains(annotation), let archive = journal.archives[annotation.id], archive.annotation == annotation else { return nil }
        return archive.data
    }
}
