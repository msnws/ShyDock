import AppKit
import ApplicationServices

/// Exported by HIServices: the window-server number of an Accessibility
/// window, so the right window is found even when two share a frame.
@_silgen_name("_AXUIElementGetWindow")
private func axWindowNumber(_ element: AXUIElement, _ number: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Carries a window's Dock-facing edge along with the pointer, through
/// Accessibility.
///
/// While the Dock is visible, an app resizing a window holds the dragged edge
/// at the Dock's strip: it reads the strip once, on the drag's first movement,
/// so hiding the Dock afterwards doesn't free the edge. But the app takes an
/// outside change to the window's frame mid-drag and carries on resizing from
/// there. So once the pointer pushes past the held edge, ShyDock sets the edge
/// to follow it, and the window runs over the Dock like any other.
///
/// Accessibility calls run on a queue of their own, so a slow app never stalls
/// ShyDock, and only the latest position is applied, so moves never pile up.
final class EdgeCarrier {
    enum Outcome { case ready, notFound, notResizable }

    private let queue = DispatchQueue(label: "dev.shydock.edge-carrier", qos: .userInteractive)
    private let lock = NSLock()
    /// The latest position asked for and not yet applied. Guarded by `lock`.
    private var latest: CGFloat?
    /// A drain is queued or running. Guarded by `lock`.
    private var draining = false

    // Only touched on `queue`.
    private var window: AXUIElement?
    private var edge: Dock.Edge = .left
    /// The window's edge opposite the Dock, which stays where it is.
    private var anchor: CGFloat = 0

    /// Finds `pid`'s window number `id`, to carry its edge facing a Dock on
    /// `edge`. Reports on the main queue; moves asked for meanwhile wait.
    func attach(pid: pid_t, id: CGWindowID, edge: Dock.Edge, done: @escaping (Outcome) -> Void) {
        queue.async { [self] in
            let outcome = find(pid: pid, id: id, edge: edge)
            DispatchQueue.main.async { done(outcome) }
        }
    }

    /// Puts the carried edge at `coordinate`: an x for a left or right Dock, a
    /// y for a bottom one, in global top-left coordinates.
    func move(to coordinate: CGFloat) {
        lock.lock()
        latest = coordinate
        let start = !draining
        draining = true
        lock.unlock()
        if start { queue.async { [self] in drain() } }
    }

    /// Lets go of the window once the moves already asked for are applied.
    func detach() {
        queue.async { [self] in window = nil }
    }

    private func drain() {
        while true {
            lock.lock()
            guard let target = latest else {
                draining = false
                lock.unlock()
                return
            }
            latest = nil
            lock.unlock()
            apply(target)
        }
    }

    private func find(pid: pid_t, id: CGWindowID, edge: Dock.Edge) -> Outcome {
        window = nil
        let app = AXUIElementCreateApplication(pid)
        // A busy app delays the carry, never ShyDock itself; still, don't wait
        // on it for long.
        AXUIElementSetMessagingTimeout(app, 0.1)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement],
              let found = windows.first(where: {
                  var number: CGWindowID = 0
                  return axWindowNumber($0, &number) == .success && number == id
              })
        else { return .notFound }
        AXUIElementSetMessagingTimeout(found, 0.1)

        var sizeSettable = DarwinBoolean(false)
        var positionSettable = DarwinBoolean(false)
        AXUIElementIsAttributeSettable(found, kAXSizeAttribute as CFString, &sizeSettable)
        AXUIElementIsAttributeSettable(found, kAXPositionAttribute as CFString, &positionSettable)
        guard sizeSettable.boolValue, positionSettable.boolValue || edge != .left,
              let frame = WindowMover.frame(of: found)
        else { return .notResizable }

        self.edge = edge
        switch edge {
        case .left: anchor = frame.maxX
        case .right: anchor = frame.minX
        case .bottom: anchor = frame.minY
        }
        window = found
        return .ready
    }

    private func apply(_ target: CGFloat) {
        guard let window, let size = WindowMover.size(of: window) else { return }
        // Never squeeze the window down to nothing.
        let minimum: CGFloat = 100
        switch edge {
        case .left:
            // The left edge is the origin, so this takes a move and a resize.
            // Move first: resizing first could run the window off the right
            // of the screen, which some apps refuse.
            guard let origin = WindowMover.origin(of: window), anchor - target >= minimum else { return }
            let width = anchor - target
            WindowMover.set(window, origin: CGPoint(x: target, y: origin.y))
            WindowMover.set(window, size: CGSize(width: width, height: size.height))
            // An app with a maximum width stops short: keep its right edge put.
            if let actual = WindowMover.size(of: window)?.width, abs(actual - width) > 1 {
                WindowMover.set(window, origin: CGPoint(x: anchor - actual, y: origin.y))
            }
        case .right:
            guard target - anchor >= minimum else { return }
            WindowMover.set(window, size: CGSize(width: target - anchor, height: size.height))
        case .bottom:
            guard target - anchor >= minimum else { return }
            WindowMover.set(window, size: CGSize(width: size.width, height: target - anchor))
        }
    }
}
