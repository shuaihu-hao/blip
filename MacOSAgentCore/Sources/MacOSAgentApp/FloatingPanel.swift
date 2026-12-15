import AppKit
import Foundation

/// Computes a safe Cocoa frame near the selection/mouse anchor without overflowing any display.
public enum ScreenPositioner {
    public static func calculatePanelOrigin(
        anchorRect: CGRect,
        panelSize: CGSize,
        visibleFrame: CGRect,
        margin: CGFloat = 12
    ) -> CGPoint {
        // Default: place directly below the anchor rect
        var x = anchorRect.minX
        var y = anchorRect.minY - panelSize.height - margin

        // If overflowing bottom, flip above the anchor
        if y < visibleFrame.minY + margin {
            y = anchorRect.maxY + margin
        }

        // Clamp horizontally and vertically inside visibleFrame
        let maxX = max(visibleFrame.minX + margin, visibleFrame.maxX - panelSize.width - margin)
        let maxY = max(visibleFrame.minY + margin, visibleFrame.maxY - panelSize.height - margin)

        x = min(max(x, visibleFrame.minX + margin), maxX)
        y = min(max(y, visibleFrame.minY + margin), maxY)
        return CGPoint(x: x, y: y)
    }
}

/// Non-activating, full-screen compatible floating panel that stays above full-screen apps without Space switching.
@MainActor
final class AgentFloatingPanel: NSPanel {
    var onEscape: (() -> Void)?

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView, .resizable],
            backing: .buffered,
            defer: false
        )
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isFloatingPanel = true
        hidesOnDeactivate = false
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        minSize = NSSize(width: 480, height: 380)
        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    func positionNear(anchorRect: CGRect) {
        let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(anchorRect.origin) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visibleFrame = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = ScreenPositioner.calculatePanelOrigin(
            anchorRect: anchorRect,
            panelSize: frame.size,
            visibleFrame: visibleFrame
        )
        setFrameOrigin(origin)
    }
}
