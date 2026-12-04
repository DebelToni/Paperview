import UIKit
import UniformTypeIdentifiers
import PDFKit

@MainActor final class OfflineUploadsController: UITableViewController, UIDocumentPickerDelegate {
    private let uploads: OfflineUploads
    private var files: [OfflineUpload] = []
    private var withheld = 0
    private var issue: String?
    private var stagingError: String?
    private var spaceID: String?
    private var timer: Timer?
    private var redacted = false
    private var adding = false
    private lazy var add = UIBarButtonItem(title: "Add PDF", style: .plain, target: self, action: #selector(chooseDestination))
    private lazy var retry = UIBarButtonItem(title: "Retry", style: .plain, target: self, action: #selector(retryUploads))

    init(uploads: OfflineUploads) { self.uploads = uploads; super.init(style: .insetGrouped) }
    required init?(coder: NSCoder) { fatalError("init(coder:) unsupported") }
    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Uploads"
        tableView.accessibilityIdentifier = "space.uploads"
        add.accessibilityIdentifier = "space.uploads.add"
        retry.accessibilityIdentifier = "space.uploads.retry"
        navigationItem.rightBarButtonItems = [add, retry]
        if navigationController?.viewControllers.first === self {
            navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(done))
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(changed(_:)), name: OfflineUploads.changed, object: uploads)
        center.addObserver(self, selector: #selector(scrub(_:)), name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(resume(_:)), name: UIApplication.didBecomeActiveNotification, object: nil)
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated); update()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in Task { @MainActor in self?.update() } }
    }
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated); timer?.invalidate(); timer = nil
    }
    @objc private func changed(_ note: Notification) { update() }
    @objc private func scrub(_ note: Notification) { redacted = true; update() }
    @objc private func resume(_ note: Notification) { redacted = false; update() }
    @objc private func done() { dismiss(animated: true) }
    @objc private func retryUploads() { uploads.drain(retryRejected: true) }
    private func update() {
        let authorized = !redacted && uploads.hasAccess
        files = []; withheld = 0; issue = nil
        if authorized {
            do { (files, withheld) = try uploads.pending(); issue = stagingError ?? uploads.issue }
            catch { issue = OfflineUploadError.damaged.localizedDescription }
        } else {
            issue = redacted ? nil : (uploads.issue ?? OfflineUploadError.unavailable.localizedDescription)
            if let presentedViewController, presentedViewController is UIDocumentPickerViewController || presentedViewController is UIAlertController {
                spaceID = nil
                presentedViewController.dismiss(animated: false)
            }
        }
        add.isEnabled = authorized && !adding && !uploads.destinations.isEmpty
        retry.isEnabled = authorized && (files.contains { $0.status.canRetry } || withheld > 0) && uploads.sending == nil
        tableView.reloadData()
    }
    @objc private func chooseDestination() {
        let spaces = uploads.destinations
        if spaces.count == 1, let space = spaces.first { choosePDF(for: space.id); return }
        guard !spaces.isEmpty else { return }
        let menu = UIAlertController(title: "Choose a Space", message: nil, preferredStyle: .actionSheet)
        for space in spaces {
            menu.addAction(UIAlertAction(title: space.title, style: .default) { [weak self] _ in self?.choosePDF(for: space.id) })
        }
        menu.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        menu.popoverPresentationController?.sourceItem = add
        present(menu, animated: true)
    }
    private func choosePDF(for id: String) {
        guard !redacted, uploads.destinations.contains(where: { $0.id == id }) else { update(); return }
        stagingError = nil
        spaceID = id
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.pdf], asCopy: false)
        picker.allowsMultipleSelection = false; picker.delegate = self
        present(picker, animated: true)
    }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { spaceID = nil }
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let id = spaceID, let url = urls.first, !redacted else { return }
        spaceID = nil; adding = true; update()
        Task {
            defer { adding = false; update() }
            do { try await uploads.enqueue(spaceID: id, pickedURL: url) }
            catch { stagingError = (error as? OfflineUploadError)?.localizedDescription ?? "The local PDF could not be saved." }
        }
    }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { files.count }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        var lines: [String] = []
        if let issue { lines.append(issue) }
        if withheld > 0 { lines.append(withheld == 1 ? "1 PDF kept on this device for an unavailable space." : "\(withheld) PDFs kept on this device for unavailable spaces.") }
        if !redacted, uploads.hasAccess, files.isEmpty, lines.isEmpty { lines.append("No pending uploads") }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
    override func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        let file = files[path.row]
        let destination = uploads.destinations.first { $0.id == file.spaceID }?.title
        let status = uploads.sending == file.id ? "Uploading…" : file.status.text
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.textLabel?.text = file.filename
        cell.detailTextLabel?.text = [destination, status].compactMap { $0 }.joined(separator: " · ")
        cell.detailTextLabel?.numberOfLines = 0
        cell.accessoryType = .disclosureIndicator
        return cell
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        tableView.deselectRow(at: path, animated: true)
        guard files.indices.contains(path.row), uploads.canPreview(files[path.row]) else { update(); return }
        let file = files[path.row]
        navigationController?.pushViewController(OfflineUploadPreviewController(uploads: uploads, file: file), animated: true)
    }
    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt path: IndexPath) -> UISwipeActionsConfiguration? {
        guard files.indices.contains(path.row), uploads.sending != files[path.row].id else { return nil }
        let file = files[path.row]
        let remove = UIContextualAction(style: .destructive, title: "Remove") { [weak self] _, _, done in
            guard let self else { done(false); return }
            let alert = UIAlertController(title: "Remove from Uploads?", message: "The queued copy will no longer be sent.", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            alert.addAction(UIAlertAction(title: "Remove", style: .destructive) { _ in
                do { try self.uploads.remove(file) } catch { self.showError(error) }
            })
            done(false); self.present(alert, animated: true)
        }
        let actions = UISwipeActionsConfiguration(actions: [remove]); actions.performsFirstActionWithFullSwipe = false
        return actions
    }
    private func showError(_ error: Error) {
        guard !redacted, presentedViewController == nil else { return }
        let alert = UIAlertController(title: "Uploads", message: (error as? OfflineUploadError)?.localizedDescription ?? "The local PDF could not be saved.", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default)); present(alert, animated: true)
    }
}

@MainActor private final class OfflineUploadPreviewController: UIViewController, PDFViewDelegate {
    private let uploads: OfflineUploads
    private let file: OfflineUpload
    private let pdf = PDFView()
    private let status = UILabel()
    private var timer: Timer?
    private var redacted = false
    private var loading = false
    private var failed = false
    init(uploads: OfflineUploads, file: OfflineUpload) { self.uploads = uploads; self.file = file; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError("init(coder:) unsupported") }
    override func viewDidLoad() {
        super.viewDidLoad(); view.backgroundColor = .systemBackground
        pdf.autoScales = true; pdf.delegate = self
        status.textAlignment = .center; status.numberOfLines = 0; status.font = .preferredFont(forTextStyle: .body)
        for subview in [pdf, status] { subview.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(subview) }
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            pdf.topAnchor.constraint(equalTo: safe.topAnchor), pdf.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
            pdf.leadingAnchor.constraint(equalTo: view.leadingAnchor), pdf.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            status.centerYAnchor.constraint(equalTo: safe.centerYAnchor), status.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 24),
            status.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -24)
        ])
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(changed(_:)), name: OfflineUploads.changed, object: uploads)
        center.addObserver(self, selector: #selector(scrub(_:)), name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(resume(_:)), name: UIApplication.didBecomeActiveNotification, object: nil)
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated); update()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in Task { @MainActor in self?.update() } }
    }
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated); timer?.invalidate(); timer = nil
    }
    @objc private func changed(_ note: Notification) { update() }
    @objc private func scrub(_ note: Notification) { redacted = true; update() }
    @objc private func resume(_ note: Notification) { redacted = false; update() }
    nonisolated func pdfViewWillClick(onLink sender: PDFView, with url: URL) {}
    private func update() {
        guard !redacted, uploads.canPreview(file) else {
            title = "Preview"; pdf.document = nil; pdf.isHidden = true
            status.text = redacted ? nil : "This queued PDF is no longer available."
            status.isHidden = redacted
            return
        }
        title = file.filename
        let hasPDF = pdf.document != nil
        pdf.isHidden = !hasPDF; status.isHidden = hasPDF
        status.text = failed ? "Preview unavailable" : "Opening PDF…"
        guard !hasPDF, !loading, !failed else { return }
        loading = true
        Task { [weak self] in
            guard let self else { return }
            let bytes = try? await uploads.preview(file)
            loading = false
            guard !redacted, uploads.canPreview(file) else { update(); return }
            if let bytes { pdf.document = PDFDocument(data: bytes) }
            failed = pdf.document == nil
            update()
        }
    }
}
