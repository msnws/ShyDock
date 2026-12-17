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
/// Dragging an edge is trickier: the app reads the strip once, on the drag's
/// first movement, and holds the edge there for the rest of the drag, even if
/// the Dock hides. So when the pointer pushes past the held edge into the
/// strip, ShyDock carries the edge along with it through Accessibility
/// (`EdgeCarrier`), and the Dock hides as the window runs over it. Until then
/// the Dock stays put, however far away the drag started. Without
/// Accessibility the Dock still hides there and stays hidden after release, so
/// the next drag goes through.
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
    /// How close to a window's edge (outside, inside) a press lands on it.
    /// AppKit starts a resize from 3 points outside an edge to 2 inside.
    private let edgeGrabZone: (outside: CGFloat, inside: CGFloat) = (4, 2)
    /// After letting go of a carried edge, how long the window counts as
    /// covering the Dock while its last moves land.
    private let carryLinger = 0.3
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
    /// When the Dock was last measured in full, the window server's copy of
    /// its rect and whether ShyDock had Accessibility then, and whether either
    /// had just changed (so the Dock may still have been animating).
    private var lastFullMeasure = Date.distantPast
    private var lastServerRect: CGRect?
    private var lastTrusted = false
    private var measureAgain = false
    private var mouseMonitor: Any?
    private var screenFrames: [CGRect] = []
    /// The strip macOS reserves for the visible Dock, measured while shown.
    private var reserve: Dock.Reserve?
    private var mouseDownAt: TimeInterval = -.infinity
    private var tracked: [CGWindowID: Tracked] = [:]

    /// A press on a window's Dock-facing edge, in case the drag runs into the
    /// Dock's strip.
    private var grab: Grab?
    private var grabCount = 0
    private let carrier = EdgeCarrier()
    /// The window whose edge was just carried, and until when it counts as
    /// covering the Dock regardless.
    private var carried: (id: CGWindowID, until: TimeInterval)?

    private struct Grab {
        let id: CGWindowID
        let pid: pid_t
        let owner: String
        /// Tells this press's Accessibility reply from an older one's.
        let number: Int
        /// The facing edge's distance from the pointer at the press, along
        /// the Dock's axis: the carried edge keeps it.
        let offset: CGFloat
        /// Where the opposite edge was at the press. It stays put while an
        /// edge is dragged, and moves when the whole window does.
        let opposite: CGFloat
        /// ShyDock's Accessibility hold on the window, looked up at the press
        /// so a carry can start without delay.
        var attachment: Attachment = .none
        /// The pointer pushed past the held edge: from then until release, the
        /// edge goes wherever the pointer does.
        var carrying = false
        /// The carried edge is in the strip, so the window covers the Dock.
        var inStrip = false
        /// The edge couldn't be carried, so the Dock was hidden instead.
        var claimed = false

        enum Attachment { case none, pending, ready, notFound, notResizable }
    }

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
        var pid: pid_t = 0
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
        log("start: dock frame \(String(describing: dockFrame)), edge \(Dock.edge), accessibility \(AXIsProcessTrusted() ? "on" : "off")")

        markActive()

        // Clicks and drags anywhere mean the user is active, and a press may
        // start a window drag. Watching mouse events from other apps needs no
        // permission (unlike keyboard events). Pointer movement and scrolling
        // also mean the user is active, but those are read once a check
        // instead (`notePointerActivity`): as events they'd arrive up to 120
        // times a second while the pointer moves, each waking ShyDock up.
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { [weak self] event in
            guard let self else { return }
            switch event.type {
            case .leftMouseDown:
                self.mouseDownAt = Date().timeIntervalSinceReferenceDate
                self.pressed(at: self.location(of: event))
            case .leftMouseDragged:
                if self.grab != nil, self.carry(to: self.location(of: event)) { self.tick() }
            case .leftMouseUp:
                self.released(at: self.location(of: event))
            default:
                break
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
        endGrab()
        carried = nil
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
        lastServerRect = nil
        tick()
    }

    // MARK: - Scheduling

    private func goFast() {
        fastUntil = Date().addingTimeInterval(fastLinger)
        activeUntil = Date().addingTimeInterval(activeLinger)
        schedule(fastInterval)
    }

    /// Called on every click and drag event: cheap unless it changes the
    /// speed (`schedule` does nothing when the interval is unchanged).
    private func markActive() {
        activeUntil = Date().addingTimeInterval(activeLinger)
        if timerInterval != fastInterval { schedule(activeInterval) }
    }

    /// Counts pointer movement and scrolling since the last check as activity,
    /// the same as `markActive` at the time they happened. Reading the time
    /// since them needs no permission and costs a few microseconds.
    private func notePointerActivity(at now: Date) {
        let idle = min(CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved),
                       CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .scrollWheel))
        let until = now.addingTimeInterval(activeLinger - idle)
        guard until > activeUntil else { return }
        activeUntil = until
        if until > now, timerInterval == quietInterval { schedule(activeInterval) }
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
    /// Time on the CPU, as opposed to waiting for the window server or the
    /// Dock to answer.
    private var statCPU: TimeInterval = 0
    private var statMeasure: TimeInterval = 0
    private var statTicks = 0
    private var statStart = Date()

    private func tick() {
        guard isRunning else { return }
        guard debug else { return tickBody() }
        let t = CFAbsoluteTimeGetCurrent()
        let c = threadCPUTime()
        tickBody()
        statCPU += threadCPUTime() - c
        statTime += CFAbsoluteTimeGetCurrent() - t
        statTicks += 1
        let span = Date().timeIntervalSince(statStart)
        if span > 5 {
            log(String(format: "stats: %d checks in %.0fs, %.3f ms each (%.3f ms on the CPU), busy %.2f%% of the time (CPU %.2f%%), measuring the Dock %.1f ms",
                       statTicks, span, statTime / Double(statTicks) * 1000, statCPU / Double(statTicks) * 1000,
                       statTime / span * 100, statCPU / span * 100, statMeasure * 1000))
            statTime = 0; statCPU = 0; statMeasure = 0; statTicks = 0; statStart = Date()
        }
    }

    private func threadCPUTime() -> TimeInterval {
        var ts = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts)
        return TimeInterval(ts.tv_sec) + TimeInterval(ts.tv_nsec) / 1e9
    }

    private func tickBody() {
        let now = Date()
        notePointerActivity(at: now)
        // Pick up auto-hide changes made outside ShyDock (System Settings).
        if now.timeIntervalSince(lastHiddenRead) > 1 {
            hidden = Dock.autohide
            lastHiddenRead = now
        }

        // Track the Dock's real size while it's visible and settled (it grows
        // and shrinks as apps open and close). Measuring it through
        // Accessibility wakes the Dock up, so that happens only when the
        // window server's copy of its rect changes, which jumps straight to
        // the new size, then once more a second later, once the Dock has
        // finished animating there; when Accessibility is turned on or off;
        // and every half minute in case.
        if !hidden, now.timeIntervalSince(lastToggle) > 0.7, now.timeIntervalSince(lastMeasure) > 1 {
            lastMeasure = now
            let t = CFAbsoluteTimeGetCurrent()
            let serverRect = Dock.windowServerRect()
            let trusted = AXIsProcessTrusted()
            let changed = serverRect != lastServerRect || trusted != lastTrusted
            if serverRect == nil || changed || measureAgain || now.timeIntervalSince(lastFullMeasure) > 30 {
                measureAgain = changed
                lastServerRect = serverRect
                lastTrusted = trusted
                lastFullMeasure = now
                if let frame = measuredFrame(), frame != dockFrame {
                    log("dock frame \(frame)")
                    dockFrame = frame
                }
            }
            reserve = Dock.reserve()
            if debug { statMeasure += CFAbsoluteTimeGetCurrent() - t }
        }
        if dockFrame == nil { dockFrame = Dock.estimatedFrame() }
        guard let dockFrame else { return }

        let scan = scanWindows(against: dockFrame, at: now.timeIntervalSinceReferenceDate)
        for s in scan.stretch {
            let ok = WindowMover.setFrame(pid: s.pid, from: s.from, to: s.to)
            log("stretch \(s.owner) past the Dock: \(ok ? "done" : "not possible (needs Accessibility)")")
        }
        if let m = scan.missedGrab, let r = reserve {
            log("carry: \(m.owner)'s edge reached the Dock without a grab")
            endGrab()
            beginGrab(id: m.id, pid: m.pid, owner: m.owner, bounds: m.bounds, offset: 0, reserve: r)
            _ = carry(to: pointer())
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

    // MARK: - Dragging an edge into the Dock

    /// On mouse down: note a press on the Dock-facing edge of the window under
    /// the pointer, which may start a resize into the Dock. Nothing changes
    /// unless the drag gets there. Uses the last scan's windows, so it costs
    /// no more than a few comparisons.
    private func pressed(at p: CGPoint) {
        endGrab()
        // A press on the Dock itself (dragging an icon) is never a window's.
        guard isRunning, !hidden, let r = reserve, let dock = dockFrame, !inDock(p, r, dock) else { return }
        let zone = edgeGrabZone.outside
        guard let (id, entry) = tracked
            .filter({ !$0.value.closing && $0.value.alpha > 0.01 && $0.value.bounds.insetBy(dx: -zone, dy: -zone).contains(p) })
            .min(by: { $0.value.order < $1.value.order })
        else { return }
        let b = entry.bounds
        guard r.screen.intersects(b), onFacingEdge(p, b, r) else { return }
        beginGrab(id: id, pid: entry.pid, owner: entry.owner, bounds: b,
                  offset: facingEdge(b, r) - along(p, r), reserve: r)
    }

    private func beginGrab(id: CGWindowID, pid: pid_t, owner: String, bounds: CGRect,
                           offset: CGFloat, reserve r: Dock.Reserve) {
        grabCount += 1
        grab = Grab(id: id, pid: pid, owner: owner, number: grabCount, offset: offset,
                    opposite: oppositeEdge(bounds, r))
        if AXIsProcessTrusted() { attach(edge: r.edge) }
    }

    /// Looks up the grabbed window through Accessibility, off the main thread.
    private func attach(edge: Dock.Edge) {
        guard let g = grab else { return }
        grab?.attachment = .pending
        let number = g.number
        carrier.attach(pid: g.pid, id: g.id, edge: edge) { [weak self] outcome in
            guard let self, var g = self.grab, g.number == number else { return }
            switch outcome {
            case .ready: g.attachment = .ready
            case .notFound: g.attachment = .notFound
            case .notResizable: g.attachment = .notResizable
            }
            if outcome != .ready {
                self.log("carry: can't move \(g.owner)'s edge (\(outcome))")
                // The next drag event falls back, if there's anything to do.
                g.carrying = false
            }
            self.grab = g
            if g.carrying || outcome != .ready { self.tick() }
        }
    }

    /// On each drag event after a grab: once the pointer pushes into the strip
    /// past the edge the app is holding back, carry the edge with it, and keep
    /// carrying it until release, in and out of the strip, so it stays exactly
    /// with the pointer. Returns whether the Dock may need to hide or show.
    private func carry(to p: CGPoint) -> Bool {
        guard var g = grab, let r = reserve else { return false }
        defer { grab = g }
        let target = carryTarget(p, g, r)
        let intoStrip = stripGap(target, r) < -1
        if g.carrying {
            carrier.move(to: target)
            guard intoStrip != g.inStrip else { return false }
            g.inStrip = intoStrip
            log("carry: \(g.owner) \(intoStrip ? "back into" : "back out of") the Dock")
            return true
        }
        // The app is holding the edge at the strip while the pointer goes on.
        // (Had the whole window moved, its opposite edge would have too.)
        guard !g.claimed, g.attachment != .notResizable, intoStrip, let b = tracked[g.id]?.bounds,
              (-10...3).contains(facingGap(b, r)),
              abs(oppositeEdge(b, r) - g.opposite) <= 2
        else { return false }

        let trusted = AXIsProcessTrusted()
        if !trusted || g.attachment == .notFound {
            // The edge can't follow. Hide the Dock anyway and keep it hidden
            // after release, so the next drag goes through.
            g.claimed = true
            tracked[g.id]?.claimsDock = true
            log("pressed: \(g.owner) resized into the Dock (\(trusted ? "window not found" : "needs Accessibility to follow the pointer"))")
            return true
        }
        if g.attachment == .none {
            grab = g
            attach(edge: r.edge)
            g = grab ?? g
        }
        g.carrying = true
        g.inStrip = true
        carrier.move(to: target)
        log("carry: \(g.owner)'s edge into the Dock")
        return true
    }

    /// On mouse up: a carried edge gets its last move, and a window left in
    /// the strip counts as covering a moment longer while that lands.
    private func released(at p: CGPoint) {
        if let g = grab, g.carrying, let r = reserve {
            let target = carryTarget(p, g, r)
            carrier.move(to: target)
            if stripGap(target, r) < -1 {
                carried = (g.id, Date().timeIntervalSinceReferenceDate + carryLinger)
            }
            log("carry: \(g.owner) let go")
        }
        endGrab()
    }

    private func endGrab() {
        if let g = grab, g.attachment != .none { carrier.detach() }
        grab = nil
    }

    /// Where a carried edge goes: the pointer, plus the distance it had from
    /// the edge at the press, no farther than the screen's edge.
    private func carryTarget(_ p: CGPoint, _ g: Grab, _ r: Dock.Reserve) -> CGFloat {
        let c = along(p, r) + g.offset
        switch r.edge {
        case .left: return max(r.screen.minX, c)
        case .right: return min(r.screen.maxX, c)
        case .bottom: return min(r.screen.maxY, c)
        }
    }

    /// The point is on the Dock: in the strip and level with the Dock.
    private func inDock(_ p: CGPoint, _ r: Dock.Reserve, _ dock: CGRect) -> Bool {
        guard stripGap(along(p, r), r) < 0 else { return false }
        switch r.edge {
        case .left, .right: return p.y >= dock.minY && p.y <= dock.maxY
        case .bottom: return p.x >= dock.minX && p.x <= dock.maxX
        }
    }

    /// Where a mouse event happened, in global top-left coordinates.
    private func location(of event: NSEvent) -> CGPoint {
        event.cgEvent?.location ?? pointer()
    }

    /// The pointer, in global top-left coordinates.
    private func pointer() -> CGPoint {
        let m = NSEvent.mouseLocation
        return CGPoint(x: m.x, y: (NSScreen.screens.first?.frame.height ?? 0) - m.y)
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
        /// A window whose edge is being dragged into the strip without
        /// ShyDock having seen the press land on it.
        var missedGrab: (id: CGWindowID, pid: pid_t, owner: String, bounds: CGRect)?
    }

    /// One pass over the normal windows on the current Space: which cover
    /// `area`, and which moved since the last pass.
    private func scanWindows(against area: CGRect, at time: TimeInterval) -> Scan {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        // Read as NSDictionary, not [String: Any]: that copies every key of
        // every window into Swift on every check, when only a few are needed.
        guard let infos = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [NSDictionary] else {
            return Scan()
        }
        let focusedPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let mouseDown = NSEvent.pressedMouseButtons & 1 != 0
        let mouse = pointer()
        let reserve = hidden ? nil : self.reserve

        var scan = Scan()
        var seen: [CGWindowID: Tracked] = [:]
        var order = 0
        for info in infos {
            // Layer 0 is ordinary app windows; menus, panels, the menu bar,
            // the Dock itself and overlays live on other layers.
            guard (info[kCGWindowLayer] as? NSNumber)?.intValue == 0,
                  let id = (info[kCGWindowNumber] as? NSNumber)?.uint32Value,
                  let pid = (info[kCGWindowOwnerPID] as? NSNumber)?.int32Value, pid != ownPID,
                  let boundsDict = info[kCGWindowBounds] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 40, bounds.height >= 40
            else { continue }
            let owner = info[kCGWindowOwnerName] as? String ?? "?"
            if owner == "Dock" || owner == "Window Server" { continue }

            let alpha = (info[kCGWindowAlpha] as? NSNumber)?.doubleValue ?? 1
            var entry = track(id: id, bounds: bounds, alpha: alpha, mouseDown: mouseDown, at: time)
            entry.pid = pid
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

            // Filled, zoomed or tiled against the strip, by macOS rather than a
            // drag: claim the Dock, and check a moment later whether macOS
            // re-filled the window once the Dock hid (above). Act while the
            // animation is still heading for the Dock, or once it settles; a
            // window animating away from the strip (un-filling) passes through
            // here and must not count. This comes before the overlap check,
            // since a window stopped at the strip usually reaches the Dock's
            // frame too, and goes by the strip as it was while the Dock showed,
            // since the Dock may hide before the animation ends.
            if let r = self.reserve, pressed(bounds, against: r, dock: area),
               entry.lastProgrammaticResize > entry.handledResize,
               time - entry.lastProgrammaticResize < 2,
               time - entry.lastMoved >= 0.06 || facingSpeed(entry, r) > 50,
               touchesSide(bounds, of: r) {
                entry.handledResize = entry.lastProgrammaticResize
                entry.claimsDock = true
                entry.stretchCheckAt = time + 0.45
                log("pressed: \(owner) filled against the Dock \(bounds)")
            }

            let overlap = bounds.intersection(area)
            if overlap.width >= 1, overlap.height >= 1 {
                if !scan.covering.contains(owner) { scan.covering.append(owner) }
                continue
            }

            // Its edge is being carried into the Dock, or just was and the last
            // moves are still landing.
            if let g = grab, g.id == id, g.carrying, g.inStrip, g.attachment == .ready {
                if !scan.covering.contains(owner) { scan.covering.append(owner) }
                continue
            }
            if let c = carried, c.id == id, time < c.until {
                if !scan.covering.contains(owner) { scan.covering.append(owner) }
                continue
            }

            if entry.claimsDock, let r = self.reserve {
                if facingGap(bounds, r) <= 3 {
                    if !scan.covering.contains(owner) { scan.covering.append(owner) }
                    continue
                }
                entry.claimsDock = false
            }

            // The pointer has gone past an edge the app is holding back, and
            // ShyDock didn't see the press land on it (an app with an unusual
            // resize border): carry the edge from here.
            if let r = reserve, mouseDown, grab?.id != id, entry.lastResized >= mouseDownAt,
               pressed(bounds, against: r, dock: area),
               pointer(mouse, pushesPast: bounds, against: r) {
                scan.missedGrab = (id, pid, owner, bounds)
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

    /// A point's coordinate along the Dock's axis: x for a side Dock, y for a
    /// bottom one.
    private func along(_ p: CGPoint, _ r: Dock.Reserve) -> CGFloat {
        r.edge == .bottom ? p.y : p.x
    }

    /// How far a coordinate along the Dock's axis is from the strip's inner
    /// edge: positive when clear of the strip, negative inside it.
    private func stripGap(_ c: CGFloat, _ r: Dock.Reserve) -> CGFloat {
        r.edge == .left ? c - r.boundary : r.boundary - c
    }

    private func facingEdge(_ b: CGRect, _ r: Dock.Reserve) -> CGFloat {
        switch r.edge {
        case .left: return b.minX
        case .right: return b.maxX
        case .bottom: return b.maxY
        }
    }

    private func oppositeEdge(_ b: CGRect, _ r: Dock.Reserve) -> CGFloat {
        switch r.edge {
        case .left: return b.maxX
        case .right: return b.minX
        case .bottom: return b.minY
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
