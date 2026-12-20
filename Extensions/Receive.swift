import AppKit
import UniformTypeIdentifiers

@objc(DriftReceiveController)
final class DriftReceiveController: NSViewController {
    private let status = NSTextField(wrappingLabelWithString: "Reading selection…")
    private let actions = NSPopUpButton()
    private let send = NSButton(title: "Continue", target: nil, action: nil)
    private var urls = [URL]()
    private let download = "Download with Drift"
    override func loadView() {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)
        stack.addArrangedSubview(status)
        status.widthAnchor.constraint(equalToConstant: 320).isActive = true
        status.maximumNumberOfLines = 3
        actions.isHidden = true
        stack.addArrangedSubview(actions)
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelRequest))
        send.target = self
        send.action = #selector(accept)
        send.isEnabled = false
        stack.addArrangedSubview(NSStackView(views: [cancel,send]))
        view = stack
        preferredContentSize = NSSize(width: 380, height: 190)
    }
    private var started = false
    override func viewWillAppear() {
        super.viewWillAppear()
        guard !started, let items = extensionContext?.inputItems as? [NSExtensionItem] else { return }
        started = true
        Task { await readSelection(items) }
    }
    func readSelection(_ items: [NSExtensionItem]) async {
        let providers = items.flatMap { $0.attachments ?? [] }
        guard providers.count <= 32 else { status.stringValue = "Select up to 32 files."; return }
        do {
            for provider in providers {
                guard let type = [UTType.fileURL,.url,.plainText].first(where: { provider.hasItemConformingToTypeIdentifier($0.identifier) }) else { throw CocoaError(.fileReadUnsupportedScheme) }
                let url: URL?
                if type == .plainText {
                    let text: String? = await withCheckedContinuation { result in
                        provider.loadObject(ofClass: NSString.self) { value, _ in
                            result.resume(returning: value as? String)
                        }
                    }
                    url = text.flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                } else {
                    url = await withCheckedContinuation { result in
                        provider.loadObject(ofClass: NSURL.self) { value, _ in
                            result.resume(returning: value as? URL)
                        }
                    }
                }
                guard let url, (type == .fileURL && url.isFileURL) ||
                        ["http","https","magnet"].contains(url.scheme?.lowercased() ?? "") else {
                    throw CocoaError(.fileReadUnsupportedScheme)
                }
                urls.append(url)
            }
            if urls.isEmpty, let text = items.first?.attributedContentText?.string,
               let url = URL(string: text), ["http","https","magnet"].contains(url.scheme?.lowercased() ?? "") { urls = [url] }
            guard let first = urls.first else { throw CocoaError(.fileReadUnsupportedScheme) }
            if urls.allSatisfy({ !$0.isFileURL || $0.pathExtension.lowercased() == "torrent" }) { actions.addItem(withTitle: download) }
            #if FINDER
            if urls.count == 1 && first.isFileURL {
                actions.addItem(withTitle: "Create Torrent with Drift")
                actions.addItem(withTitle: first.hasDirectoryPath ? "Watch Folder with Drift" : "Verify SHA-256 with Drift")
                actions.addItem(withTitle: "Show Transfer in Drift")
            }
            #endif
            guard actions.numberOfItems > 0 else { throw CocoaError(.fileReadUnsupportedScheme) }
            status.stringValue = urls.count == 1 ? (first.isFileURL ? first.lastPathComponent : first.host ?? "Magnet link") : "\(urls.count) downloads"
            actions.isHidden = actions.numberOfItems == 1
            if actions.isHidden { send.title = actions.titleOfSelectedItem ?? download }
            send.isEnabled = true
        } catch { status.stringValue = "Select a download link or torrent file." }
    }
    @objc private func cancelRequest() { extensionContext?.cancelRequest(withError: CocoaError(.userCancelled)) }
    @objc private func accept() {
        guard let choice = actions.titleOfSelectedItem, !urls.isEmpty else { return }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.writeObjects(urls as [NSURL])
        if NSPerformService(choice, board) {
            extensionContext?.completeRequest(returningItems: nil)
        } else {
            status.stringValue = "Drift’s service is unavailable. Open Drift and check System Settings → Keyboard → Keyboard Shortcuts → Services."
        }
    }
}
