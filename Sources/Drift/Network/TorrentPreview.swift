// SPDX-License-Identifier: GPL-3.0-only
import Foundation

struct TorrentPreview: Sendable {
    let title: String
    let details: String
    let files: [String]

    init(_ data: Data) throws {
        guard data.count <= 8 * 1024 * 1024,
              let root = try Bencode.decode(data).dictValue, let info = root["info"]?.dictValue,
              let name = info["name.utf-8"]?.stringValue ?? info["name"]?.stringValue,
              let piece = info["piece length"]?.intValue, piece > 0 else { throw BoostError.metaBad("Invalid metadata") }
        title = String(name.prefix(240))
        var total: Int64 = 0
        var count = 0
        var rows = [String]()
        func add(_ path: String, _ length: Int64?) throws {
            guard let length, length >= 0, total <= Int64.max - length, !path.isEmpty else { throw BoostError.metaBad("Invalid file") }
            total += length
            count += 1
            if count <= 200 { rows.append(String(path.prefix(350)) + "   ·   " + ByteCountFormatter.string(fromByteCount: length, countStyle: .file)) }
        }
        if let list = info["files"]?.listValue {
            for entry in list {
                let item = entry.dictValue
                let path = (item?["path.utf-8"] ?? item?["path"])?.listValue?.compactMap(\.stringValue).joined(separator: "/")
                try add(path ?? "", item?["length"]?.intValue)
            }
        } else if let tree = info["file tree"]?.dictValue {
            func visit(_ node: [String:Bencode], _ path: String) throws {
                for key in node.keys.sorted() {
                    guard let child = node[key]?.dictValue else { throw BoostError.metaBad("Invalid tree") }
                    if key.isEmpty { try add(path, child["length"]?.intValue) }
                    else { try visit(child, String((path.isEmpty ? key : path + "/" + key).prefix(350))) }
                }
            }
            try visit(tree,"")
        } else { try add(title, info["length"]?.intValue) }
        guard count > 0 else { throw BoostError.metaBad("No files") }
        if count > rows.count { rows.append("… and \(count - rows.count) more") }
        files = rows
        var trackers = Set((root["announce-list"]?.listValue ?? []).flatMap { $0.listValue ?? [] }.compactMap(\.stringValue))
        if let one = root["announce"]?.stringValue { trackers.insert(one) }
        let size = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        let unit = ByteCountFormatter.string(fromByteCount: piece, countStyle: .file)
        details = "\(size)  ·  \(count) \(count == 1 ? "file" : "files")  ·  \(info["private"]?.intValue == 1 ? "Private" : "Public")\nTrackers  \(trackers.count)     Piece size  \(unit)"
    }
}
