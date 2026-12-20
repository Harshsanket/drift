// SPDX-License-Identifier: GPL-3.0-only
import AppKit

// This launcher accepts no input and never reads the clipboard.
let prompt = URL(string: "drift-download://prompt")!
if !NSWorkspace.shared.open(prompt) {
    let alert = NSAlert()
    alert.messageText = "Open Drift first"
    alert.informativeText = "Check that Drift is installed and the Spotlight launcher is enabled in Settings → Security."
    alert.runModal()
}
