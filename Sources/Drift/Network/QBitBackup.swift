// SPDX-License-Identifier: GPL-3.0-only
import Foundation

enum QBitBackup {
    static func locate(in applicationSupport: [URL] = FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask
    )) -> URL? {
        let files = FileManager.default
        for support in applicationSupport {
            let folder = support.appending(path: "qBittorrent/BT_backup", directoryHint: .isDirectory)
            guard let entries = try? files.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
            ) else { continue }
            if entries.contains(where: { entry in
                entry.pathExtension == "torrent"
                    && (try? entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                    && files.isReadableFile(atPath: entry.path)
            }) {
                return folder
            }
        }
        return nil
    }
}
