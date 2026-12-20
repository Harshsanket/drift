import AppKit
import Quartz

@objc(DriftPreviewController)
final class DriftPreviewController: NSViewController, QLPreviewingController {
    private let output = NSTextView()
    override func loadView() {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 640, height: 470))
        output.isEditable = false
        output.isVerticallyResizable = true
        output.textContainerInset = NSSize(width: 22, height: 20)
        output.autoresizingMask = [.width]
        output.textContainer?.widthTracksTextView = true
        scroll.hasVerticalScroller = true
        scroll.documentView = output
        view = scroll
        preferredContentSize = scroll.frame.size
    }
    func preparePreviewOfFile(at url: URL) async throws {
        let preview = try await Task.detached {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            return try TorrentPreview(handle.read(upToCount: 8 * 1024 * 1024 + 1) ?? Data())
        }.value
        _ = view
        let text = NSMutableAttributedString(string: preview.title + "\n\n", attributes: [.font: NSFont.boldSystemFont(ofSize: 21), .foregroundColor: NSColor.labelColor])
        text.append(NSAttributedString(string: preview.details + "\n\n", attributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.secondaryLabelColor]))
        text.append(NSAttributedString(string: preview.files.joined(separator: "\n\n"), attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]))
        output.textStorage?.setAttributedString(text)
    }
}
