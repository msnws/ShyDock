import AppKit
import ApplicationServices

/// Resizes other apps' windows through the Accessibility API. Used to stretch
/// a window that macOS filled or zoomed up to the Dock's reserved strip on out
/// to the screen edge, so it behaves like a maximized window on Ubuntu.
enum WindowMover {
    /// Finds `pid`'s window currently at `bounds` (global top-left
    /// coordinates) and gives it `target`. Returns whether it got there.
    @discardableResult
    static func setFrame(pid: pid_t, from bounds: CGRect, to target: CGRect) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let app = AXUIElementCreateApplication(pid)
        // Don't let a busy app stall ShyDock's main thread.
        AXUIElementSetMessagingTimeout(app, 0.25)

        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement]
        else { return false }

        guard let window = windows.first(where: { frame(of: $0).map { close($0, bounds) } ?? false })
        else { return false }

        // Size, position, size: some apps clamp a size that would run off
        // screen from the old position, so set it again once moved.
        set(window, size: target.size)
        set(window, origin: target.origin)
        set(window, size: target.size)
        return frame(of: window).map { close($0, target, tolerance: 4) } ?? false
    }

    private static func frame(of window: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef
        else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(posRef as! AXValue, .cgPoint, &origin)
        AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
        return CGRect(origin: origin, size: size)
    }

    private static func set(_ window: AXUIElement, origin: CGPoint) {
        var origin = origin
        if let value = AXValueCreate(.cgPoint, &origin) {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
        }
    }

    private static func set(_ window: AXUIElement, size: CGSize) {
        var size = size
        if let value = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value)
        }
    }

    private static func close(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 2) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance &&
            abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }
}
