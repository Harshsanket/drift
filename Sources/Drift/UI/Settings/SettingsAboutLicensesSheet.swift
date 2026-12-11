// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct LicensesSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var selectedID = "drift"

    struct LicenseItem: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let text: String
    }

    private let items: [LicenseItem] = [
        LicenseItem(
            id: "drift",
            title: "Drift (GNU GPL v3.0)",
            subtitle: "Application & Swift Frontend · GPL-3.0-only",
            text: Self.loadLicenseText(
                bundleName: "LICENSE",
                repoRelative: "LICENSE",
                fallback: """
                Drift — Native BitTorrent Client for macOS
                Copyright (C) 2026 Harsh Sanket

                This program is free software: you can redistribute it and/or modify
                it under the terms of the GNU General Public License as published by
                the Free Software Foundation, either version 3 of the License.

                This program is distributed in the hope that it will be useful,
                but WITHOUT ANY WARRANTY; without even the implied warranty of
                MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
                GNU General Public License for more details.

                See https://www.gnu.org/licenses/gpl-3.0.html for the full license text.
                """
            )
        ),
        LicenseItem(
            id: "libtorrent",
            title: "libtorrent-rasterbar",
            subtitle: "BitTorrent Protocol Engine · BSD 3-Clause License",
            text: Self.loadLicenseText(
                bundleName: "libtorrent-LICENSE",
                repoRelative: "engine/licenses/libtorrent-LICENSE",
                fallback: """
                Copyright (c) 2003-2026, Arvid Norberg
                All rights reserved.

                Redistribution and use in source and binary forms, with or without
                modification, are permitted provided that the following conditions are met:

                1. Redistributions of source code must retain the above copyright notice,
                   this list of conditions and the following disclaimer.
                2. Redistributions in binary form must reproduce the above copyright
                   notice, this list of conditions and the following disclaimer in the
                   documentation and/or other materials provided with the distribution.
                3. Neither the name of the author nor the names of its contributors may be
                   used to endorse or promote products derived from this software without
                   specific prior written permission.
                """
            )
        ),
        LicenseItem(
            id: "boost",
            title: "Boost C++ Libraries",
            subtitle: "Boost.JSON & System · Boost Software License 1.0",
            text: Self.loadLicenseText(
                bundleName: "boost-LICENSE-1_0.txt",
                repoRelative: "engine/licenses/boost-LICENSE-1_0.txt",
                fallback: "Boost Software License - Version 1.0 - August 17th, 2003\nhttps://www.boost.org/LICENSE_1_0.txt"
            )
        ),
        LicenseItem(
            id: "openssl",
            title: "OpenSSL",
            subtitle: "Cryptography & TLS · Apache License 2.0",
            text: Self.loadLicenseText(
                bundleName: "openssl-LICENSE.txt",
                repoRelative: "engine/licenses/openssl-LICENSE.txt",
                fallback: "Apache License, Version 2.0\nhttps://www.apache.org/licenses/LICENSE-2.0"
            )
        ),
        LicenseItem(
            id: "partout",
            title: "Partout",
            subtitle: "WireGuard & OpenVPN Tunnel Core · GNU GPL v3.0",
            text: Self.loadLicenseText(
                bundleName: "partout-LICENSE",
                repoRelative: "ThirdParty/partout/LICENSE",
                fallback: "Partout — OpenVPN & WireGuard library\nLicensed under the GNU General Public License v3.0.\nhttps://github.com/partout-io/partout"
            )
        ),
        LicenseItem(
            id: "sparkle",
            title: "Sparkle",
            subtitle: "macOS Software Update Framework · MIT License",
            text: """
            Copyright (c) 2006 Andy Matuschak.
            Copyright (c) 2009-2013 Elgato Systems GmbH.
            Copyright (c) 2011-2014 Kornel Lesinski.
            Copyright (c) 2015-2026 Sparkle Project contributors.

            Permission is hereby granted, free of charge, to any person obtaining a copy
            of this software and associated documentation files (the "Software"), to deal
            in the Software without restriction, including without limitation the rights
            to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
            copies of the Software, and to permit persons to whom the Software is
            furnished to do so, subject to the following conditions:

            The above copyright notice and this permission notice shall be included in
            all copies or substantial portions of the Software.
            """
        )
    ]

    private var currentItem: LicenseItem {
        items.first { $0.id == selectedID } ?? items[0]
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Licenses & Open Source Attribution")
                    .font(.headline)
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
            }
            .padding(14)

            Divider()

            HSplitView {
                List(items, selection: $selectedID) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                            .font(.callout.weight(.medium))
                        Text(item.subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                    .tag(item.id)
                }
                .frame(minWidth: 220, idealWidth: 240, maxWidth: 280)

                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(currentItem.title)
                            .font(.title3.weight(.semibold))
                        Text(currentItem.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Divider()
                        Text(currentItem.text)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(16)
                }
            }
        }
        .frame(width: 720, height: 500)
    }

    private static func loadLicenseText(bundleName: String, repoRelative: String, fallback: String) -> String {
        if let res = Bundle.main.resourceURL?.appendingPathComponent("Licenses/\(bundleName)"),
           let text = try? String(contentsOf: res, encoding: .utf8), !text.isEmpty {
            return text
        }
        let cwdURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(repoRelative)
        if let text = try? String(contentsOf: cwdURL, encoding: .utf8), !text.isEmpty {
            return text
        }
        return fallback
    }
}
