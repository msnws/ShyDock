import AppKit

/// Watches on-screen windows and hides the Dock while one of them covers it,
/// showing it again once nothing does: Ubuntu Dock's "intellihide".
///
/// To feel instant without burning battery it checks at three speeds, and
/// right away on app and Space changes:
/// - **Quiet**: 5 times a second when nothing has happened for a few seconds.
/// - **Active**: 20 times a second while the pointer moves, the mouse is
///   clicked, or anything changes.
/// - **Fast**: every display frame (120 Hz) while a window is moving near the
///   Dock, and briefly after it stops.
///
/// It hides the moment a window touches the Dock. It shows the moment the
/// Dock's area is clear and windows have stopped moving, or right away when the
/// window is clearly heading away. Slow motion near the Dock waits until the
/// area has been clear a moment, so dragging along its edge doesn't flicker.
///
/// While the Dock is shown, macOS keeps a strip clear for it: Fill, Zoom,
/// tiling and edge-resizing all stop at that strip, so a window ends up
/// pressed against the Dock without ever covering it. ShyDock treats that as
/// covering when it's deliberate. A window macOS is resizing against the strip
/// hides the Dock; macOS then re-fills tiled windows out to the screen edge by
/// itself, and anything it doesn't (classic Zoom) is stretched there through
/// Accessibility.
///
/// Resizing is trickier: an app reads the strip once, on the first movement
/// of an edge drag, and holds the edge to it for the rest of the drag. So the
/// Dock hides the moment you press on a window's Dock-facing edge, a few
/// milliseconds before that first movement, and stays hidden until you let
/// go. If that race is ever lost, the Dock hides when the pointer pushes past
/// the held edge and stays hidden after release, so the next drag goes through.
final class Intellihide {
    enum Mode: String, CaseIterable {
        case allWindows
        case focusedApp

        var title: String {
            switch self {
            case .allWindows: return "Any Window"
            case .focusedApp: return "Windows of the Focused App"
            }
        }
    }

    var mode: Mode = .allWindows { didSet { tick() } }

    private(set) var isRunning = false
    private(set) var dockFrame: CGRect?
    private(set) var overlappingApps: [String] = []
    var onChange: (() -> Void)?

    // Timing. All in seconds.
    private let quietInterval = 0.2
    private let activeInterval = 0.05
    /// How long the active speed lasts after the last sign of activity.
    private let activeLinger = 3.0
    private let fastInterval = 1.0 / 120
    /// How long fast checking continues after the last nearby motion.
    private let fastLinger = 0.6
    /// While windows are moving, how long the Dock's area must stay clear
    /// before the Dock comes back.
    private let movingShowDelay = 0.15
    /// Windows count as settled once none has moved for this long.
    private let settleTime = 0.05
    /// Slower than this (points per second) and a window isn't projected ahead.
    private let minProjectSpeed: CGFloat = 300
    /// A window moving within this distance of the Dock may still turn back,
    /// unless it's clearly heading away.
    private let nearDistance: CGFloat = 120
    /// Windows moving within this distance of the Dock get fast checking;
    /// farther away, the active speed is quick enough to notice them coming.
    private let fastDistance: CGFloat = 400
    /// Pressing on a Dock-facing window edge hides the Dock only when that
    /// edge is this close to it, so resizing a window across the screen
    /// leaves the Dock alone.
    private let edgeGrabDistance: CGFloat = 400
    /// How close to a window's edge (outside, inside) a press still grabs it.
    private let edgeGrabZone: (outside: CGFloat, inside: CGFloat) = (7, 4)
    /// How far ahead to look when judging whether a window is heading away.
    private let leavingLookahead = 0.15

    private var timer: Timer?
    private var timerInterval: TimeInterval = 0
    private var fastUntil = Date.distantPast
    private var activeUntil = Date.distantPast
    /// What ShyDock last set, so checks needn't ask the Dock every time.
    private var hidden = false
    private var lastHiddenRead = Date.distantPast
    private var lastMotion = Date.distantPast
    private var clearSince: Date?
    private var lastToggle = Date.distantPast
    private var lastMeasure = Date.distantPast
    private var mouseMonitor: Any?
    private var screenFrames: [CGRect] = []
    /// The strip macOS reserves for the visible Dock, measured while shown.
    private var reserve: Dock.Reserve?
    private var mouseDownAt: TimeInterval = -.infinity
    private var tracked: [CGWindowID: Tracked] = [:]

    private struct Tracked {
        var bounds: CGRect
        var time: TimeInterval
        /// Velocity of each edge (minX, minY, maxX, maxY), points per second.
        var velocity: (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        var lastMoved: TimeInterval
        var alpha: Double
        /// Fading out: macOS's close animation. Counts as already gone.
        var closing = false
        var lastResized: TimeInterval = -.infinity
        /// Last resize made with the mouse button up: Fill, Zoom, tiling.
        var lastProgrammaticResize: TimeInterval = -.infinity
        var handledResize: TimeInterval = -.infinity
        /// Pressed against the Dock's strip on purpose: counts as covering
        /// until the window pulls away from it.
        var claimsDock = false
        /// When to check whether macOS re-filled the window after the Dock
        /// hid, and stretch it if not.
        var stretchCheckAt: TimeInterval?
        /// Its Dock-facing edge is being dragged: keeps the Dock hidden until
        /// the mouse button comes up.
        var dragClaim = false
        var owner = ""
        /// Position in the last scan, front to back.
        var order = 0
    }

    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private let debug = ProcessInfo.processInfo.environment["SHYDOCK_DEBUG"] != nil

    func start() {
        guard !isRunning else { return }
        isRunning = true
        hidden = Dock.autohide
        lastHiddenRead = Date()
        screenFrames = NSScreen.screens.map(\.frame)
        if !hidden { reserve = Dock.reserve() }
        dockFrame = hidden ? Dock.estimatedFrame() : measuredFrame()
        log("start: dock frame \(String(describing: dockFrame)), edge \(Dock.edge)")

        markActive()

        // Pointer movement and clicks anywhere mean the user is active, and a
        // click may start a window drag. Watching mouse events from other apps
        // needs no permission (unlike keyboard events).
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .mouseMoved, .scrollWheel]
        ) { [weak self] event in
            guard let self else { return }
            if event.type == .leftMouseDown {
                self.mouseDownAt = Date().timeIntervalSinceReferenceDate
                self.edgeGrab()
            }
            self.markActive()
            if event.type == .leftMouseUp { self.tick() }
        }

        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification,
                     NSWorkspace.didActivateApplicationNotification,
                     NSWorkspace.didHideApplicationNotification,
                     NSWorkspace.didUnhideApplicationNotification,
                     NSWorkspace.didTerminateApplicationNotification] {
            ws.addObserver(self, selector: #selector(somethingChanged), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        tick()
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        timer?.invalidate()
        timer = nil
        timerInterval = 0
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        tracked = [:]
        overlappingApps = []
        onChange?()
    }

    @objc private func somethingChanged() {
        markActive()
        tick()
    }

    @objc private func screensChanged() {
        // This also fires whenever the Dock hides or shows, since that changes
        // each screen's usable area. Only start over when the displays
        // themselves changed; otherwise keep the exact frame measured while
        // the Dock was visible. (Moving the Dock to another edge is caught by
        // the regular re-measure once it's visible.)
        let frames = NSScreen.screens.map(\.frame)
        guard frames != screenFrames else { return }
        screenFrames = frames
        log("displays changed")
        dockFrame = hidden ? Dock.estimatedFrame() : measuredFrame()
        tick()
    }

    // MARK: - Scheduling

    private func goFast() {
        fastUntil = Date().addingTimeInterval(fastLinger)
        activeUntil = Date().addingTimeInterval(activeLinger)
        schedule(fastInterval)
    }

    /// Called on every pointer move: cheap unless it changes the speed
    /// (`schedule` does nothing when the interval is unchanged).
    private func markActive() {
        activeUntil = Date().addingTimeInterval(activeLinger)
        if timerInterval != fastInterval { schedule(activeInterval) }
    }

    private func schedule(_ interval: TimeInterval) {
        guard interval != timerInterval else { return }
        timer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.tick() }
        timer.tolerance = interval == fastInterval ? 0 : 0.01
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        timerInterval = interval
        log(interval == fastInterval ? "fast" : interval == activeInterval ? "active" : "quiet")
    }

    // MARK: - Loop

    private var statTime: TimeInterval = 0
    private var statTicks = 0
    private var statStart = Date()

    private func tick() {
        guard isRunning else { return }
        guard debug else { return tickBody() }
        let t = CFAbsoluteTimeGetCurrent()
        tickBody()
        statTime += CFAbsoluteTimeGetCurrent() - t
        statTicks += 1
        if Date().timeIntervalSince(statStart) > 5 {
            log(String(format: "stats: %d checks in 5s, %.3f ms each, busy %.2f%% of the time",
                       statTicks, statTime / Double(statTicks) * 1000, statTime / 5 * 100))
            statTime = 0; statTicks = 0; statStart = Date()
        }
    }

    private func tickBody() {
        let now = Date()
        // Pick up auto-hide changes made outside ShyDock (System Settings).
        if now.timeIntervalSince(lastHiddenRead) > 1 {
            hidden = Dock.autohide
            lastHiddenRead = now
        }

        // Track the Dock's real size while it's visible and settled (it grows
        // and shrinks as apps open and close).
        if !hidden, now.timeIntervalSince(lastToggle) > 0.7, now.timeIntervalSince(lastMeasure) > 1 {
            lastMeasure = now
            if let frame = measuredFrame(), frame != dockFrame {
                log("dock frame \(frame)")
                dockFrame = frame
            }
            reserve = Dock.reserve()
        }
        if dockFrame == nil { dockFrame = Dock.estimatedFrame() }
        guard let dockFrame else { return }

        let scan = scanWindows(against: dockFrame, at: now.timeIntervalSinceReferenceDate)
        for s in scan.stretch {
            let ok = WindowMover.setFrame(pid: s.pid, from: s.from, to: s.to)
            log("stretch \(s.owner) past the Dock: \(ok ? "done" : "not possible (needs Accessibility)")")
        }
        if scan.anyMoved {
            lastMotion = now
            if scan.movingNear { goFast() } else { markActive() }
        }
        if timerInterval == fastInterval, now > fastUntil {
            schedule(now < activeUntil ? activeInterval : quietInterval)
        } else if timerInterval == activeInterval, now > activeUntil {
            schedule(quietInterval)
        }

        if scan.covering != overlappingApps {
            overlappingApps = scan.covering
            onChange?()
        }

        let sinceToggle = now.timeIntervalSince(lastToggle)
        if !scan.covering.isEmpty {
            clearSince = nil
            if !hidden, sinceToggle > 0.05 {
                log("hide (covered by \(scan.covering.joined(separator: ", ")))")
                setHidden(true, at: now)
            }
            return
        }

        if clearSince == nil { clearSince = now }
        guard hidden, sinceToggle > 0.05 else { return }
        // Show at once when nothing is moving, or the only motion is a window
        // heading away from the Dock. Slow motion near the Dock might turn
        // back, so that waits until the area has been clear a moment.
        let settled = now.timeIntervalSince(lastMotion) >= settleTime
        let clearLongEnough = now.timeIntervalSince(clearSince!) >= movingShowDelay
        if settled || !scan.lingering || clearLongEnough {
            log("show")
            setHidden(false, at: now)
        }
    }

    /// On mouse down: if the press is on the Dock-facing edge of the window
    /// under the pointer, hide the Dock right now, before the app reads the
    /// strip on the drag's first movement. Uses the last scan's windows, so it
    /// costs no more than a few comparisons.
    private func edgeGrab() {
        guard isRunning, !hidden, let r = reserve else { return }
        let m = NSEvent.mouseLocation
        let p = CGPoint(x: m.x, y: (NSScreen.screens.first?.frame.height ?? 0) - m.y)
        let zone = edgeGrabZone.outside
        guard let (id, entry) = tracked
            .filter({ !$0.value.closing && $0.value.alpha > 0.01 && $0.value.bounds.insetBy(dx: -zone, dy: -zone).contains(p) })
            .min(by: { $0.value.order < $1.value.order })
        else { return }
        let b = entry.bounds
        guard r.screen.intersects(b), facingGap(b, r) < edgeGrabDistance, onFacingEdge(p, b, r) else { return }
        tracked[id]?.dragClaim = true
        log("edge grab: \(entry.owner), hiding before the drag starts")
        setHidden(true, at: Date())
        goFast()
    }

    /// The point is on the window's resize edge that faces the Dock.
    private func onFacingEdge(_ p: CGPoint, _ b: CGRect, _ r: Dock.Reserve) -> Bool {
        let (out, ins) = edgeGrabZone
        switch r.edge {
        case .left:
            return p.x >= b.minX - out && p.x <= b.minX + ins && p.y >= b.minY - out && p.y <= b.maxY + out
        case .right:
            return p.x <= b.maxX + out && p.x >= b.maxX - ins && p.y >= b.minY - out && p.y <= b.maxY + out
        case .bottom:
            return p.y <= b.maxY + out && p.y >= b.maxY - ins && p.x >= b.minX - out && p.x <= b.maxX + out
        }
    }

    private func setHidden(_ hidden: Bool, at now: Date) {
        Dock.autohide = hidden
        self.hidden = hidden
        lastHiddenRead = now
        activeUntil = now.addingTimeInterval(activeLinger)
        lastToggle = now
        onChange?()
    }

    private func measuredFrame() -> CGRect? {
        guard let raw = Dock.accessibilityFrame() else { return Dock.estimatedFrame() }
        return Dock.normalized(raw, edge: Dock.edge) ?? dockFrame ?? Dock.estimatedFrame()
    }

    // MARK: - Windows

    private struct Scan {
        /// Apps with a window over the Dock's area right now.
        var covering: [String] = []
        var anyMoved = false
        /// A window is moving close enough to the Dock to need fast checking.
        var movingNear = false
        /// Windows macOS just filled or zoomed against the Dock's strip, to
        /// stretch out to the screen edge.
        var stretch: [(pid: pid_t, owner: String, from: CGRect, to: CGRect)] = []
        /// A window is moving near the Dock and not clearly heading away.
        var lingering = false
    }

    /// One pass over the normal windows on the current Space: which cover
    /// `area`, and which moved since the last pass.
    private func scanWindows(against area: CGRect, at time: TimeInterval) -> Scan {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let infos = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return Scan()
        }
        let focusedPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let mouseDown = NSEvent.pressedMouseButtons & 1 != 0
        let mouse: CGPoint = {
            let m = NSEvent.mouseLocation
            return CGPoint(x: m.x, y: (NSScreen.screens.first?.frame.height ?? 0) - m.y)
        }()
        let reserve = hidden ? nil : self.reserve

        var scan = Scan()
        var seen: [CGWindowID: Tracked] = [:]
        var order = 0
        for info in infos {
            // Layer 0 is ordinary app windows; menus, panels, the menu bar,
            // the Dock itself and overlays live on other layers.
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 40, bounds.height >= 40
            else { continue }
            let owner = info[kCGWindowOwnerName as String] as? String ?? "?"
            if owner == "Dock" || owner == "Window Server" { continue }

            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1
            var entry = track(id: id, bounds: bounds, alpha: alpha, mouseDown: mouseDown, at: time)
            entry.owner = owner
            entry.order = order
            order += 1
            defer { seen[id] = entry }
            if entry.closing || alpha <= 0.01 { continue }
            if entry.lastMoved == time {
                scan.anyMoved = true
                if gap(bounds, area) < fastDistance { scan.movingNear = true }
            }

            if mode == .focusedApp, pid != focusedPID { continue }

            // A while after the Dock hid for a filled window: if it's still
            // stopped at the old strip, macOS didn't re-fill it, so stretch
            // it. One that re-filled now reaches into the strip; one that's
            // being restored has pulled away from it. Neither is touched.
            if let at = entry.stretchCheckAt, time >= at {
                entry.stretchCheckAt = nil
                if entry.claimsDock, let r = self.reserve, (-10...3).contains(facingGap(bounds, r)) {
                    scan.stretch.append((pid, owner, bounds, stretched(bounds, past: r)))
                }
            }

            let overlap = bounds.intersection(area)
            if overlap.width >= 1, overlap.height >= 1 {
                if !scan.covering.contains(owner) { scan.covering.append(owner) }
                continue
            }

            if entry.dragClaim {
                if mouseDown {
                    if !scan.covering.contains(owner) { scan.covering.append(owner) }
                    continue
                }
                // Let go: keep the Dock hidden only if the edge ended up at or
                // inside the strip.
                entry.dragClaim = false
                if let r = self.reserve, facingGap(bounds, r) <= 3 { entry.claimsDock = true }
            }

            if entry.claimsDock, let r = self.reserve {
                if facingGap(bounds, r) <= 3 {
                    if !scan.covering.contains(owner) { scan.covering.append(owner) }
                    continue
                }
                entry.claimsDock = false
            }

            if let r = reserve, pressed(bounds, against: r, dock: area) {
                // Filled, zoomed or tiled against the strip, by macOS rather
                // than a drag. Act while the animation is still heading for the
                // Dock, or once it settles; a window animating away from the
                // strip (un-filling) passes through here and must not count.
                if entry.lastProgrammaticResize > entry.handledResize,
                   time - entry.lastProgrammaticResize < 2,
                   time - entry.lastMoved >= 0.06 || facingSpeed(entry, r) > 50,
                   touchesSide(bounds, of: r) {
                    entry.handledResize = entry.lastProgrammaticResize
                    entry.claimsDock = true
                    entry.stretchCheckAt = time + 0.45
                    log("pressed: \(owner) filled against the Dock \(bounds)")
                }
                // Edge dragged into the strip: the pointer has gone past the
                // window's edge, which macOS is holding back.
                else if mouseDown, entry.lastResized >= mouseDownAt,
                        pointer(mouse, pushesPast: bounds, against: r) {
                    entry.claimsDock = true
                    log("pressed: \(owner) resized into the Dock \(bounds)")
                }
                if entry.claimsDock {
                    if !scan.covering.contains(owner) { scan.covering.append(owner) }
                    continue
                }
            }

            if time - entry.lastMoved <= settleTime, gap(bounds, area) < nearDistance {
                let leaving = projected(entry, at: time, by: leavingLookahead).map {
                    !$0.intersects(area) && gap($0, area) > gap(bounds, area)
                } ?? false
                if !leaving { scan.lingering = true }
            }
        }
        tracked = seen
        return scan
    }

    /// Updates a window's tracked bounds and smoothed edge velocities.
    private func track(id: CGWindowID, bounds: CGRect, alpha: Double, mouseDown: Bool,
                       at time: TimeInterval) -> Tracked {
        guard var entry = tracked[id] else {
            // New on screen (opened, unhidden, or arrived from another
            // Space): not motion, just a new window.
            return Tracked(bounds: bounds, time: time, lastMoved: -.infinity, alpha: alpha)
        }
        // Opacity falling means the window is closing; rising back to fully
        // opaque means it wasn't after all.
        if alpha < entry.alpha - 0.005 { entry.closing = true }
        else if alpha >= 0.999 { entry.closing = false }
        entry.alpha = alpha
        let dt = time - entry.time
        if bounds != entry.bounds, dt > 0.001 {
            let old = entry.bounds
            let v = (CGFloat((bounds.minX - old.minX) / dt), CGFloat((bounds.minY - old.minY) / dt),
                     CGFloat((bounds.maxX - old.maxX) / dt), CGFloat((bounds.maxY - old.maxY) / dt))
            // Two scans can land within one window-server frame, so a single
            // sample is noisy: blend it with the last one.
            entry.velocity = ((v.0 + entry.velocity.0) / 2, (v.1 + entry.velocity.1) / 2,
                              (v.2 + entry.velocity.2) / 2, (v.3 + entry.velocity.3) / 2)
            entry.lastMoved = time
            if bounds.size != old.size {
                entry.lastResized = time
                if !mouseDown { entry.lastProgrammaticResize = time }
            }
        } else if time - entry.lastMoved > settleTime {
            entry.velocity = (0, 0, 0, 0)
        }
        entry.bounds = bounds
        entry.time = time
        return entry
    }

    /// Where a moving window will be `ahead` seconds from now, or nil if it
    /// isn't moving fast enough to bother.
    private func projected(_ entry: Tracked, at time: TimeInterval, by ahead: TimeInterval) -> CGRect? {
        let v = entry.velocity
        guard time - entry.lastMoved <= settleTime,
              max(abs(v.0), abs(v.1), abs(v.2), abs(v.3)) >= minProjectSpeed
        else { return nil }
        let b = entry.bounds
        let t = CGFloat(ahead)
        let minX = b.minX + v.0 * t, minY = b.minY + v.1 * t
        let maxX = b.maxX + v.2 * t, maxY = b.maxY + v.3 * t
        guard maxX > minX, maxY > minY else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    // MARK: - Pressed against the Dock's strip

    /// How far a window's Dock-facing edge is from the strip's inner edge:
    /// positive when clear of it, negative when it reaches into the strip.
    private func facingGap(_ b: CGRect, _ r: Dock.Reserve) -> CGFloat {
        switch r.edge {
        case .left: return b.minX - r.boundary
        case .right: return r.boundary - b.maxX
        case .bottom: return r.boundary - b.maxY
        }
    }

    /// How fast the window's Dock-facing edge moves toward the Dock (points
    /// per second; negative when moving away).
    private func facingSpeed(_ e: Tracked, _ r: Dock.Reserve) -> CGFloat {
        switch r.edge {
        case .left: return -e.velocity.0
        case .right: return e.velocity.2
        case .bottom: return e.velocity.3
        }
    }

    /// The window's facing edge sits at the strip (macOS's Fill lands a few
    /// points inside it), alongside the Dock.
    private func pressed(_ b: CGRect, against r: Dock.Reserve, dock: CGRect) -> Bool {
        guard r.screen.intersects(b), (-10...3).contains(facingGap(b, r)) else { return false }
        switch r.edge {
        case .left, .right: return b.minY < dock.maxY && b.maxY > dock.minY
        case .bottom: return b.minX < dock.maxX && b.maxX > dock.minX
        }
    }

    /// Also flush with a neighbouring side of the usable area, as Fill, Zoom
    /// and tiles are; a window that merely ended up near the strip isn't.
    private func touchesSide(_ b: CGRect, of r: Dock.Reserve) -> Bool {
        let v = r.visible
        switch r.edge {
        case .left, .right: return min(abs(b.minY - v.minY), abs(b.maxY - v.maxY)) <= 4
        case .bottom: return min(abs(b.minX - v.minX), abs(b.maxX - v.maxX)) <= 4
        }
    }

    /// The window with its facing edge moved out to the screen edge.
    private func stretched(_ b: CGRect, past r: Dock.Reserve) -> CGRect {
        switch r.edge {
        case .left: return CGRect(x: r.screen.minX, y: b.minY, width: b.maxX - r.screen.minX, height: b.height)
        case .right: return CGRect(x: b.minX, y: b.minY, width: r.screen.maxX - b.minX, height: b.height)
        case .bottom: return CGRect(x: b.minX, y: b.minY, width: b.width, height: r.screen.maxY - b.minY)
        }
    }

    /// The pointer is in the strip, past the window's held-back edge and
    /// level with the window.
    private func pointer(_ m: CGPoint, pushesPast b: CGRect, against r: Dock.Reserve) -> Bool {
        let slack: CGFloat = 40
        switch r.edge {
        case .left:
            return m.x < r.boundary - 2 && m.x < b.minX - 2 && m.y > b.minY - slack && m.y < b.maxY + slack
        case .right:
            return m.x > r.boundary + 2 && m.x > b.maxX + 2 && m.y > b.minY - slack && m.y < b.maxY + slack
        case .bottom:
            return m.y > r.boundary + 2 && m.y > b.maxY + 2 && m.x > b.minX - slack && m.x < b.maxX + slack
        }
    }

    /// Distance between two rects; 0 when they touch or overlap.
    private func gap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let dx = max(0, max(a.minX - b.maxX, b.minX - a.maxX))
        let dy = max(0, max(a.minY - b.maxY, b.minY - a.maxY))
        return (dx * dx + dy * dy).squareRoot()
    }

    private func log(_ message: @autoclosure () -> String) {
        guard debug else { return }
        let stamp = String(format: "%.4f", Date().timeIntervalSince1970)
        print("[ShyDock \(stamp)] \(message())")
        fflush(stdout)
    }
}
