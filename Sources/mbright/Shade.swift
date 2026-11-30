// Software dimming with a black, click-through window over a display instead of a gamma change.
// Unlike gamma it works with Night Shift, HDR and colour profiles; the window lives in the daemon.
import AppKit

/// A borderless window keeps its frame, instead of being squeezed below the menu bar.
private final class ShadeWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

enum Shade {
    private static var windows: [CGDirectDisplayID: NSWindow] = [:]

    /// Covers a display with black at `alpha` (0 removes the shade). Any thread; runs on the main thread, in order.
    static func set(_ id: CGDirectDisplayID, alpha: Double) { onMain { show(id, alpha) } }

    private static func show(_ id: CGDirectDisplayID, _ alpha: Double) {
        let screen = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id }
        guard alpha > 0, let screen else { windows[id]?.orderOut(nil); return }
        let w = windows[id] ?? makeWindow()
        windows[id] = w
        w.setFrame(screen.frame, display: false)
        w.alphaValue = alpha
        w.orderFrontRegardless()
    }

    private static func makeWindow() -> NSWindow {
        let w = ShadeWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        w.backgroundColor = .black
        w.isOpaque = false
        w.hasShadow = false
        w.animationBehavior = .none
        w.ignoresMouseEvents = true
        w.isReleasedWhenClosed = false
        w.level = .screenSaver  // above the menu bar and Dock, below the cursor
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        w.sharingType = .none   // screenshots and recordings show the undimmed picture
        return w
    }
}
