// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import AppKit

// MARK: - Window transparency

/// Makes the main window non-opaque so behind-the-window materials (the
/// sidebar) can show the desktop through it. Everything that must stay solid
/// draws its own opaque background on top of the clear window.
struct TransparentWindowAttachment: NSViewRepresentable {
    final class Probe: NSView {
        private static var didApplyTestSize = false
        private weak var configuredWindow: NSWindow?
        private var trafficLightUpdatePending = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        override func layout() {
            super.layout()
            updateTrafficLightsAfterLayout()
        }

        func apply() {
            guard let window else { return }
            if configuredWindow !== window {
                configuredWindow = window
                window.isOpaque = false
                window.backgroundColor = .clear
                // The window shadow would also wrap the floating dock.
                window.hasShadow = false
                window.minSize = NSSize(width: 760, height: 500)
                window.titlebarAppearsTransparent = true
                window.titleVisibility = .hidden
                if !window.styleMask.contains(.fullSizeContentView) {
                    window.styleMask.insert(.fullSizeContentView)
                }
                Self.applyTestSize(window)
            }
            updateTrafficLightsAfterLayout()
        }

        private func updateTrafficLightsAfterLayout() {
            guard !trafficLightUpdatePending else { return }
            trafficLightUpdatePending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.trafficLightUpdatePending = false
                if let window = self.window {
                    // SwiftUI can restore its window background after rebuilding chrome.
                    if window.isOpaque { window.isOpaque = false }
                    if window.backgroundColor != .clear { window.backgroundColor = .clear }
                    if window.hasShadow { window.hasShadow = false }
                }
                self.positionTrafficLights()
            }
        }

        private func positionTrafficLights() {
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            let centerY = window.frame.height - DesignSystem.Metrics.trafficLightCenterFromTop
            var leading = DesignSystem.Metrics.trafficLightLeading
            for type: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                guard let button = window.standardWindowButton(type), let parent = button.superview else { continue }
                let centerInParent = parent.convert(NSPoint(x: leading, y: centerY), from: nil)
                let available = parent.bounds.insetBy(dx: 0, dy: button.frame.height / 2)
                let newY = min(max(centerInParent.y, available.minY), available.maxY) - button.frame.height / 2
                if abs(button.frame.minX - centerInParent.x) > 0.5 || abs(button.frame.minY - newY) > 0.5 {
                    button.setFrameOrigin(NSPoint(x: centerInParent.x, y: newY))
                }
                leading += button.frame.width + DesignSystem.Metrics.trafficLightGap
            }
        }

        /// Verification-only: --test-size=1200x800 or --test-size=fullscreen
        /// (or env DRIFT_TEST_SIZE) resizes the window for multi-size screenshots.
        private static func applyTestSize(_ window: NSWindow) {
            guard !didApplyTestSize else { return }
            var spec = ProcessInfo.processInfo.environment["DRIFT_TEST_SIZE"]
            if spec == nil {
                for arg in ProcessInfo.processInfo.arguments where arg.hasPrefix("--test-size=") {
                    spec = String(arg.dropFirst("--test-size=".count))
                }
            }
            guard let spec else { return }
            didApplyTestSize = true
            // Re-apply after the window finishes restoring its saved frame.
            for delay in [0.0, 1.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    resize(window, to: spec)
                }
            }
        }

        private static func resize(_ window: NSWindow, to spec: String) {
            if spec == "fullscreen" {
                if !window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
            } else {
                let parts = spec.split(separator: "x")
                if parts.count == 2, let w = Double(parts[0]), let h = Double(parts[1]) {
                    var frame = window.frame
                    frame.size = NSSize(width: w, height: h)
                    window.setFrame(frame, display: true)
                }
            }
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ nsView: Probe, context: Context) {
        nsView.apply()
    }
}

// MARK: - Frosted backgrounds

struct FrostedBackground: NSViewRepresentable {
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var material: NSVisualEffectView.Material = .sidebar
    var onMake: ((NSVisualEffectView) -> Void)? = nil

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = blendingMode
        view.material = material
        view.state = .active
        onMake?(view)
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// Invisible AppKit probe placed behind the floating Liquid Glass dock so
/// table-row interaction monitors know the exact dock bounds.
struct DockBoundsProbe: NSViewRepresentable {
    var onMake: (NSView) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        onMake(view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        onMake(nsView)
    }
}
