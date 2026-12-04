import Foundation
import UIKit

/// Foreground-only reconciliation of existing journals for closed, pinned documents.
@MainActor final class OfflineEditSync {
    enum Result { case settled, retry }

    struct Scope {
        let api: SpaceAPI
        let library: OfflineLibrary
        let entry: OfflineLibrary.EditSyncPin
        let identity: String
        let isActive: @MainActor () -> Bool

        @MainActor func check() throws {
            try Task.checkCancellation()
            guard isActive(), library.accountIdentity(api: api) == identity,
                  library.allowsEditSync(api: api, entry: entry) else { throw CancellationError() }
        }
    }

    // Deliberately omit the account from the lock key: authentication can change
    // while an editor is opening. A hidden editor still owns its loaded journal.
    private struct Key: Hashable {
        let origin: String
        let kind: OfflineLibrary.Kind
        let id: String
        init(_ api: SpaceAPI, _ kind: OfflineLibrary.Kind, _ id: String) {
            let url = api.origin
            origin = "\(url.scheme?.lowercased() ?? "")://\(url.host?.lowercased() ?? ""):\(url.port ?? (url.scheme == "https" ? 443 : 80))"
            self.kind = kind; self.id = id
        }
    }
    private final class Editor {
        weak var owner: AnyObject?
        init(_ owner: AnyObject) { self.owner = owner }
    }
    private static var editors: [Key: Editor] = [:]
    private static var headless: [Key: Task<Void, Never>] = [:]

    /// Mandatory at the start of native editor open, before reading any journal.
    static func claimEditor(api: SpaceAPI, kind: OfflineLibrary.Kind, id: String, owner: AnyObject) async -> Bool {
        let key = Key(api, kind, id)
        while let work = headless[key], !Task.isCancelled { await work.value }
        guard !Task.isCancelled else { return false }
        if let prior = editors[key]?.owner { return prior === owner }
        editors = editors.filter { $0.value.owner != nil }
        editors[key] = Editor(owner)
        return true
    }

    private struct Stamp: Equatable {
        let size: Int
        let modified: Date
        let inode: UInt64
        init?(_ url: URL) {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = attrs[.size] as? NSNumber, let modified = attrs[.modificationDate] as? Date,
                  let inode = attrs[.systemFileNumber] as? NSNumber else { return nil }
            self.size = size.intValue; self.modified = modified; self.inode = inode.uint64Value
        }
    }
    private struct Receipt {
        let stamp: Stamp
        let nextAttempt: Date
        let failures: Int
    }
    private let api: SpaceAPI
    private let library: OfflineLibrary
    private let readerDirectory: URL
    private let boardDirectory: URL
    private let isActive: @MainActor () -> Bool
    private var receipts: [URL: Receipt] = [:]
    private var batch: Task<Void, Never>?
    private var current: Task<Void, Never>?

    init(api: SpaceAPI, readerDirectory: URL, boardDirectory: URL, library: OfflineLibrary? = nil,
         isActive: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .active }) {
        self.api = api; self.readerDirectory = readerDirectory; self.boardDirectory = boardDirectory
        self.library = library ?? .shared; self.isActive = isActive
    }

    @discardableResult func drain() -> Task<Void, Never>? {
        if let batch { return batch }
        guard isActive(), let identity = library.accountIdentity(api: api) else { return nil }
        let work = Task { [weak self] in
            guard let self else { return }
            await self.run(identity: identity)
        }
        batch = work
        return work
    }
    func cancel() {
        batch?.cancel(); current?.cancel()
    }
    /// Wait for this document only. Cancelling an in-flight PUT could make its
    /// result uncertain; the interactive session also checks the gate itself.
    func prepareToOpen(kind: OfflineLibrary.Kind, id: String) async {
        if let work = Self.headless[Key(api, kind, id)] { await work.value }
    }

    private func run(identity: String) async {
        defer { batch = nil }
        let entries = library.editSyncEntries(api: api)
        for entry in entries {
            let scope = Scope(api: api, library: library, entry: entry, identity: identity, isActive: isActive)
            guard !Task.isCancelled, isActive(), library.accountIdentity(api: api) == identity else { return }
            guard (try? scope.check()) != nil else { continue }
            let key = Key(api, entry.kind, entry.id)
            guard Self.editors[key]?.owner == nil, Self.headless[key] == nil else { continue }
            let file: URL
            let reconcile: @MainActor () async throws -> Result
            switch entry.kind {
            case .paper:
                let session = PaperSession(api: api, paperID: entry.id, storageDirectory: readerDirectory, library: library)
                file = session.journalURL(identity)
                reconcile = { try await session.syncClosedPin(scope) }
            case .board:
                let session = BoardSession(api: api, spaceID: entry.id, storageDirectory: boardDirectory)
                file = session.journalURL(identity)
                reconcile = { try await session.syncClosedPin(scope) }
            }
            guard let stamp = Stamp(file) else { continue }
            let prior = receipts[file].flatMap { $0.stamp == stamp ? $0 : nil }
            if let prior, prior.nextAttempt > Date() { continue }
            let work = Task {
                defer { Self.headless[key] = nil }
                let result: Result
                do {
                    try scope.check()
                    result = try await reconcile()
                } catch is CancellationError { return }
                catch {
                    guard (try? scope.check()) != nil else { return }
                    if (error as? PaperError)?.deniesAccess == true {
                        library.invalidate(api: api, kind: entry.kind, id: entry.id)
                        return
                    }
                    result = .retry
                }
                guard !Task.isCancelled, let updated = Stamp(file) else { return }
                let failures = result == .retry ? min(5, (prior?.failures ?? 0) + 1) : 0
                let next = failures == 0 ? .distantFuture : Date().addingTimeInterval(min(120, Double(5 << failures)))
                receipts[file] = Receipt(stamp: updated, nextAttempt: next, failures: failures)
            }
            Self.headless[key] = work; current = work
            await work.value
            current = nil
        }
    }
}
