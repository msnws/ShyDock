import AppKit
import ApplicationServices

/// Turns the Dock's auto-hide on and off, and reads where the Dock sits.
///
/// Toggling uses the Dock's own private `CoreDock` calls from
/// ApplicationServices (the same thing System Settings does), so the Dock
/// slides away and back with its normal animation and needs no restart and
/// no Automation permission. If those calls ever disappear, it falls back to
/// asking System Events through AppleScript.
enum Dock {
    enum Edge: String { case bottom, left, right }

    private typealias GetFn = @convention(c) () -> DarwinBoolean
    private typealias SetFn = @convention(c) (DarwinBoolean) -> Void

    private static let handle = dlopen(
        "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY)

    private static let getAutoHide: GetFn? = {
        guard let sym = dlsym(handle, "CoreDockGetAutoHideEnabled") else { return nil }
        return unsafeBitCast(sym, to: GetFn.self)
    }()

    private static let setAutoHide: SetFn? = {
        guard let sym = dlsym(handle, "CoreDockSetAutoHideEnabled") else { return nil }
        return unsafeBitCast(sym, to: SetFn.self)
    }()

    static var autohide: Bool {
        get {
            if let getAutoHide { return getAutoHide().boolValue }
            return dockPref("autohide") as? Bool ?? false
        }
        set {
            if let setAutoHide {
                setAutoHide(DarwinBoolean(newValue))
            } else {
                let script = "tell application \"System Events\" to set autohide of dock preferences to \(newValue)"
                NSAppleScript(source: script)?.executeAndReturnError(nil)
            }
        }
    }

    static var edge: Edge {
        Edge(rawValue: dockPref("orientation") as? String ?? "bottom") ?? .bottom
    }

    static var tileSize: CGFloat {
        CGFloat((dockPref("tilesize") as? NSNumber)?.doubleValue ?? 48)
    }

    private static func dockPref(_ key: String) -> Any? {
        let app = "com.apple.dock" as CFString
        CFPreferencesAppSynchronize(app)
        return CFPreferencesCopyAppValue(key as CFString, app)
    }

    // MARK: - Geometry

    private typealias MainConnectionFn = @convention(c) () -> Int32
    private typealias GetDockRectFn = @convention(c) (Int32, UnsafeMutablePointer<CGRect>, UnsafeMutablePointer<Int32>) -> Int32

    private static let skyLight = dlopen(
        "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)

    private static let windowServerConnection: Int32? = {
        guard let sym = dlsym(skyLight, "SLSMainConnectionID") else { return nil }
        return unsafeBitCast(sym, to: MainConnectionFn.self)()
    }()

    private static let getDockRect: GetDockRectFn? = {
        guard let sym = dlsym(skyLight, "SLSGetDockRectWithReason") else { return nil }
        return unsafeBitCast(sym, to: GetDockRectFn.self)
    }()

    /// The window server's copy of the Dock's rect, read through SkyLight
    /// (private). The Dock updates it whenever it changes size or place, so
    /// reading it is a cheap way to notice that without asking the Dock,
    /// which wakes the Dock up. Its size is zero while the Dock is hidden;
    /// nil if the call isn't there.
    ///
    /// Read only, never written: writing it from another process leaves the
    /// Dock out of step with the window server until the Dock restarts.
    static func windowServerRect() -> CGRect? {
        guard let getDockRect, let windowServerConnection else { return nil }
        var rect = CGRect.zero
        var reason: Int32 = 0
        guard getDockRect(windowServerConnection, &rect, &reason) == 0 else { return nil }
        return rect
    }

    /// The Dock's frame from the Accessibility API, in global top-left
    /// coordinates (the same space as CGWindowList bounds). Needs the
    /// Accessibility permission. Only meaningful while the Dock is shown.
    static func accessibilityFrame() -> CGRect? {
        guard AXIsProcessTrusted(),
              let dockApp = NSRunningApplication.runningApplications(
                  withBundleIdentifier: "com.apple.dock").first
        else { return nil }

        let app = AXUIElementCreateApplication(dockApp.processIdentifier)
        var children: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXChildrenAttribute as CFString, &children) == .success,
              let elements = children as? [AXUIElement]
        else { return nil }

        for element in elements {
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
            guard (role as? String) == kAXListRole as String else { continue }

            var posRef: CFTypeRef?
            var sizeRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
                  AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
                  let posRef, let sizeRef
            else { continue }

            var origin = CGPoint.zero
            var size = CGSize.zero
            AXValueGetValue(posRef as! AXValue, .cgPoint, &origin)
            AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
            let frame = CGRect(origin: origin, size: size)
            if frame.width > 10, frame.height > 10 { return frame }
        }
        return nil
    }

    /// A conservative guess when Accessibility isn't granted: a strip along
    /// the Dock's whole screen edge, as thick as the space the Dock reserves
    /// (or its tile size plus padding when that can't be read).
    static func estimatedFrame() -> CGRect? {
        let edge = self.edge
        guard let screen = dockScreen(edge: edge) else { return nil }
        let full = screen.frame
        let visible = screen.visibleFrame

        var thickness: CGFloat
        switch edge {
        case .bottom: thickness = visible.minY - full.minY
        case .left: thickness = visible.minX - full.minX
        case .right: thickness = full.maxX - visible.maxX
        }
        if thickness < 8 { thickness = tileSize + 24 }

        let nsRect: CGRect
        switch edge {
        case .bottom: nsRect = CGRect(x: full.minX, y: full.minY, width: full.width, height: thickness)
        case .left: nsRect = CGRect(x: full.minX, y: full.minY, width: thickness, height: full.height)
        case .right: nsRect = CGRect(x: full.maxX - thickness, y: full.minY, width: thickness, height: full.height)
        }
        return toGlobalTopLeft(nsRect)
    }

    /// Stretches a measured Dock frame to its screen edge and pads it a
    /// little, so a window in the sliver between the Dock and the edge still
    /// counts as covering it.
    static func normalized(_ frame: CGRect, edge: Edge) -> CGRect? {
        guard let screen = NSScreen.screens.map({ toGlobalTopLeft($0.frame) })
            .max(by: { $0.intersection(frame).area < $1.intersection(frame).area }),
              screen.intersection(frame).area > frame.area * 0.8
        else { return nil } // mostly off-screen: the Dock is hidden, not a usable frame

        var rect = frame.insetBy(dx: -4, dy: -4)
        switch edge {
        case .bottom: rect.size.height = screen.maxY - rect.minY
        case .left: rect.size.width = rect.maxX - screen.minX; rect.origin.x = screen.minX
        case .right: rect.size.width = screen.maxX - rect.minX
        }
        return rect.intersection(screen)
    }

    /// The strip macOS keeps clear for the visible Dock. Fill, Zoom, tiling
    /// and edge-resizing all stop at its inner edge (`boundary`).
    struct Reserve {
        var edge: Edge
        /// The Dock's screen and its usable area, in global top-left coordinates.
        var screen: CGRect
        var visible: CGRect
        /// x of the strip's inner edge for a left or right Dock, y for a bottom one.
        var boundary: CGFloat
    }

    /// Only meaningful while the Dock is shown (auto-hide off); nil when no
    /// screen reserves space for it.
    static func reserve() -> Reserve? {
        let edge = self.edge
        guard let screen = NSScreen.screens.first(where: { reservesSpace($0, edge: edge) }) else { return nil }
        let full = toGlobalTopLeft(screen.frame)
        let visible = toGlobalTopLeft(screen.visibleFrame)
        let boundary: CGFloat
        switch edge {
        case .left: boundary = visible.minX
        case .right: boundary = visible.maxX
        case .bottom: boundary = visible.maxY
        }
        return Reserve(edge: edge, screen: full, visible: visible, boundary: boundary)
    }

    private static func reservesSpace(_ screen: NSScreen, edge: Edge) -> Bool {
        let f = screen.frame, v = screen.visibleFrame
        switch edge {
        case .bottom: return v.minY - f.minY > 8
        case .left: return v.minX - f.minX > 8
        case .right: return f.maxX - v.maxX > 8
        }
    }

    /// The screen showing the Dock: the one whose usable area is inset on
    /// the Dock's edge, else the main (menu bar) screen.
    private static func dockScreen(edge: Edge) -> NSScreen? {
        NSScreen.screens.first { reservesSpace($0, edge: edge) } ?? NSScreen.screens.first
    }

    /// AppKit screen rects have a bottom-left origin; window bounds from
    /// CGWindowList use a top-left origin on the main display.
    static func toGlobalTopLeft(_ rect: CGRect) -> CGRect {
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: rect.minX, y: mainHeight - rect.maxY, width: rect.width, height: rect.height)
    }
}

extension CGRect {
    var area: CGFloat { isNull || isEmpty ? 0 : width * height }
}
