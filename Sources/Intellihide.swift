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
    }

    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private let debug = ProcessInfo.processInfo.environment["SHYDOCK_DEBUG"] != nil

    func start() {
        guard !isRunning else { return }
        isRunning = true
        hidden = Dock.autohide
        lastHiddenRead = Date()
        screenFrames = NSScreen.screens.map(\.frame)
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
        }
        if dockFrame == nil { dockFrame = Dock.estimatedFrame() }
        guard let dockFrame else { return }

        let scan = scanWindows(against: dockFrame, at: now.timeIntervalSinceReferenceDate)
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

        var scan = Scan()
        var seen: [CGWindowID: Tracked] = [:]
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
            let entry = track(id: id, bounds: bounds, alpha: alpha, at: time)
            seen[id] = entry
            if entry.closing || alpha <= 0.01 { continue }
            if entry.lastMoved == time {
                scan.anyMoved = true
                if gap(bounds, area) < fastDistance { scan.movingNear = true }
            }

            if mode == .focusedApp, pid != focusedPID { continue }

            let overlap = bounds.intersection(area)
            if overlap.width >= 1, overlap.height >= 1 {
                if !scan.covering.contains(owner) { scan.covering.append(owner) }
            } else if time - entry.lastMoved <= settleTime, gap(bounds, area) < nearDistance {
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
    private func track(id: CGWindowID, bounds: CGRect, alpha: Double, at time: TimeInterval) -> Tracked {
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
