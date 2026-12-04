import UIKit

@MainActor final class OfflineLibraryController: UITableViewController {
    private let api: SpaceAPI
    private let openPaper: (String) -> Void
    private let openBoard: (String) -> Void
    private var entries: [OfflineLibrary.Entry] = []
    private var timer: Timer?

    init(api: SpaceAPI, openPaper: @escaping (String) -> Void, openBoard: @escaping (String) -> Void) {
        self.api = api; self.openPaper = openPaper; self.openBoard = openBoard
        super.init(style: .plain)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) unsupported") }
    override func viewDidLoad() {
        super.viewDidLoad(); title = "Offline library"; tableView.accessibilityIdentifier = "offline.library"
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated); reload()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in Task { @MainActor in self?.reload() } }
    }
    override func viewWillDisappear(_ animated: Bool) { super.viewWillDisappear(animated); timer?.invalidate(); timer = nil }
    @objc private func reload() {
        entries = OfflineLibrary.shared.entries(api: api)
        var empty = UIContentUnavailableConfiguration.empty(); empty.image = UIImage(systemName: "arrow.down.circle")
        empty.text = OfflineAccess.current(api: api) == nil ? "Reconnect to verify access" : "No offline downloads"
        contentUnavailableConfiguration = entries.isEmpty ? empty : nil
        tableView.reloadData()
    }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { entries.count }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let entry = entries[indexPath.row], cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.imageView?.image = UIImage(systemName: entry.kind == .paper ? "doc" : "rectangle.on.rectangle")
        cell.textLabel?.text = entry.title; cell.accessoryType = .disclosureIndicator
        cell.accessibilityIdentifier = (entry.kind == .paper ? "offline.paper." : "offline.space.") + entry.id
        return cell
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard entries.indices.contains(indexPath.row) else { return }
        let entry = entries[indexPath.row]
        guard OfflineAccess.permits(api: api, spaceID: entry.spaceID) else { reload(); return }
        if entry.kind == .paper { openPaper(entry.id) } else { openBoard(entry.id) }
    }
    override func tableView(_ tableView: UITableView, commit editingStyle: UITableViewCell.EditingStyle, forRowAt indexPath: IndexPath) {
        guard editingStyle == .delete, entries.indices.contains(indexPath.row) else { return }
        let entry = entries[indexPath.row]
        do { try OfflineLibrary.shared.unpin(api: api, kind: entry.kind, id: entry.id); reload() }
        catch { let alert = UIAlertController(title: "Couldn’t remove download", message: error.localizedDescription, preferredStyle: .alert); alert.addAction(UIAlertAction(title: "OK", style: .default)); present(alert, animated: true) }
    }
    override func tableView(_ tableView: UITableView, titleForDeleteConfirmationButtonForRowAt indexPath: IndexPath) -> String? { "Remove download" }
}
