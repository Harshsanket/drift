// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import XCTest
@testable import Drift

final class TableObservationTests: XCTestCase {
    @MainActor
    func testTableResetsAndReattachment() throws {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 480, height: 260)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let content = try XCTUnwrap(window.contentView)
        let scroll = NSScrollView(frame: frame)
        let probe = TorrentTableProbe(frame: frame)
        content.addSubview(scroll)
        content.addSubview(probe)
        for _ in 0..<5 {
            let table = NSTableView(frame: frame)
            table.addTableColumn(NSTableColumn(identifier: .init("name")))
            scroll.documentView = table
            probe.configureTable()
            XCTAssertTrue(probe.observedTable === table)
            for _ in 0..<20 {
                table.usesAutomaticRowHeights = true
                table.usesAlternatingRowBackgroundColors = true
                table.rowHeight = probe.targetRowHeight + 4
                table.intercellSpacing = NSSize(width: 1, height: 2)
                table.gridStyleMask = .solidHorizontalGridLineMask
                XCTAssertFalse(table.usesAutomaticRowHeights)
                XCTAssertFalse(table.usesAlternatingRowBackgroundColors)
                XCTAssertEqual(table.rowHeight, probe.targetRowHeight)
                XCTAssertEqual(table.intercellSpacing.height, 0)
                XCTAssertTrue(table.gridStyleMask.isEmpty)
            }
        }
        probe.removeFromSuperview()
    }
}
