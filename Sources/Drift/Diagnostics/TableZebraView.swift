// SPDX-License-Identifier: GPL-3.0-only
import AppKit

/// Paints fixed-height stripes beneath real rows and continues the pattern
/// into the unused table space. Resizing only changes how many bands fit.
final class TableZebraView: NSView {
    var debugLog: ((String) -> Void)?
    private var loggedFirstDraw = false

    var isDarkAppearance = false {
        didSet {
            if oldValue != isDarkAppearance { needsDisplay = true }
        }
    }

    var rowCount = 0 {
        didSet {
            if oldValue != rowCount { needsDisplay = true }
        }
    }

    static func stripeColors(isDarkAppearance: Bool) -> (even: NSColor, odd: NSColor) {
        if isDarkAppearance {
            return (NSColor(white: 0.16, alpha: 1), NSColor(white: 0.20, alpha: 1))
        }
        return (NSColor(white: 0.99, alpha: 1), NSColor(white: 0.955, alpha: 1))
    }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        autoresizingMask = [.width, .height]
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        autoresizingMask = [.width, .height]
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if !loggedFirstDraw {
            loggedFirstDraw = true
            debugLog?("zebra draw bounds=\(bounds)")
        }
        let colors = Self.stripeColors(isDarkAppearance: isDarkAppearance)
        colors.even.setFill()
        dirtyRect.fill()

        guard let table = superview as? NSTableView else { return }
        colors.odd.setFill()

        let visibleRows = table.rows(in: dirtyRect)
        if visibleRows.location != NSNotFound, visibleRows.length > 0 {
            for row in visibleRows.location..<NSMaxRange(visibleRows) where !row.isMultiple(of: 2) {
                table.rect(ofRow: row).intersection(dirtyRect).fill()
            }
        }

        let realRows = table.numberOfRows
        let blankRowsStart = realRows > 0 ? table.rect(ofRow: realRows - 1).maxY : bounds.minY
        let rowHeight = table.rowHeight
        let firstBlankRow = max(0, Int(floor((dirtyRect.minY - blankRowsStart) / rowHeight)))
        let lastY = min(dirtyRect.maxY, bounds.maxY)
        var row = firstBlankRow
        var y = blankRowsStart + CGFloat(row) * rowHeight
        while y < lastY {
            if !(row + realRows).isMultiple(of: 2) {
                NSRect(x: bounds.minX, y: y, width: bounds.width, height: rowHeight)
                    .intersection(dirtyRect).fill()
            }
            row += 1
            y += rowHeight
        }
    }
}

/// Extends the last stripe to the viewport edge where the scroll clearance
/// leaves space below the native table document.
final class TableViewportBackdrop: NSView {
    private var rowCount = 0
    private var stripeHeight = DesignSystem.Metrics.tableRowHeight
    private var anchorY: CGFloat = 0
    private var isDarkAppearance = false

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private weak var observedTable: NSTableView?
    private(set) var exposedArea = NSRect.zero

    func update(table: NSTableView, dark: Bool) {
        guard let scroll = table.enclosingScrollView else { return }
        if observedTable !== table {
            observedTable = table
            let center = NotificationCenter.default
            center.removeObserver(self)
            scroll.contentView.postsBoundsChangedNotifications = true
            table.postsFrameChangedNotifications = true
            center.addObserver(self, selector: #selector(reposition), name: NSView.boundsDidChangeNotification,
                               object: scroll.contentView)
            center.addObserver(self, selector: #selector(reposition), name: NSView.frameDidChangeNotification,
                               object: table)
        }
        // NSScrollView may tile its accessory views across the whole viewport.
        // Keep our coordinates stable and only paint below the document.
        if frame != scroll.bounds { frame = scroll.bounds }
        let viewport = convert(scroll.contentView.bounds, from: scroll.contentView)
        let bottom = convert(table.bounds, from: table).maxY
        let start = min(viewport.maxY, max(viewport.minY, bottom))
        let area = NSRect(x: viewport.minX, y: start, width: viewport.width, height: viewport.maxY - start)
        let frameChanged = exposedArea != area
        exposedArea = area
        let rows = table.numberOfRows
        let endOfRows = rows == 0 ? table.bounds.minY : table.rect(ofRow: rows - 1).maxY
        let anchor = convert(NSPoint(x: 0, y: endOfRows), from: table).y
        guard frameChanged || stripeHeight != table.rowHeight || rowCount != rows || anchorY != anchor || isDarkAppearance != dark else { return }
        stripeHeight = table.rowHeight
        rowCount = rows
        anchorY = anchor
        isDarkAppearance = dark
        needsDisplay = true
    }

    @objc private func reposition() {
        guard let table = observedTable else { return }
        update(table: table, dark: isDarkAppearance)
    }

    override func draw(_ dirtyRect: NSRect) {
        let dirtyRect = dirtyRect.intersection(exposedArea)
        guard !dirtyRect.isEmpty, stripeHeight > 0 else { return }
        let colors = TableZebraView.stripeColors(isDarkAppearance: isDarkAppearance)
        colors.even.setFill()
        dirtyRect.fill()
        colors.odd.setFill()
        var index = Int(floor((dirtyRect.minY - anchorY) / stripeHeight))
        var y = anchorY + CGFloat(index) * stripeHeight
        while y < dirtyRect.maxY {
            if !(index + rowCount).isMultiple(of: 2) {
                NSRect(x: bounds.minX, y: y, width: bounds.width, height: stripeHeight)
                    .intersection(dirtyRect).fill()
            }
            index += 1
            y += stripeHeight
        }
    }
}
