import AppKit

/// Watches on-screen windows and hides the Dock while one of them covers it,
/// showing it again once nothing does: Ubuntu Dock's "intellihide".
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

    /// How long the Dock's area must stay clear before the Dock comes back.
    /// Stops it bouncing while a window is dragged along its edge.
    var showDelay: TimeInterval = 0.25

    private(set) var isRunning = false
    private(set) var dockFrame: CGRect?
    private(set) var overlappingApps: [String] = []
    var onChange: (() -> Void)?

    private var timer: Timer?
    private var clearSince: Date?
    private var lastToggle = Date.distantPast
    private var lastMeasure = Date.distantPast
    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private let debug = ProcessInfo.processInfo.environment["SHYDOCK_DEBUG"] != nil

    func start() {
        guard !isRunning else { return }
        isRunning = true
        dockFrame = Dock.autohide ? Dock.estimatedFrame() : measuredFrame()
        log("start: dock frame \(String(describing: dockFrame)), edge \(Dock.edge)")

        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in self?.tick() }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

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
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        overlappingApps = []
        onChange?()
    }

    @objc private func somethingChanged() { tick() }

    @objc private func screensChanged() {
        // The Dock may have moved or resized; forget the old frame.
        dockFrame = Dock.autohide ? Dock.estimatedFrame() : measuredFrame()
        tick()
    }

    // MARK: - Loop

    private func tick() {
        guard isRunning else { return }
        let now = Date()
        let hidden = Dock.autohide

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

        let covering = coveringApps(of: dockFrame)
        if covering != overlappingApps {
            overlappingApps = covering
            onChange?()
        }

        let sinceToggle = now.timeIntervalSince(lastToggle)
        if !covering.isEmpty {
            clearSince = nil
            if !hidden, sinceToggle > 0.2 {
                log("hide (covered by \(covering.joined(separator: ", ")))")
                setHidden(true, at: now)
            }
        } else {
            if clearSince == nil { clearSince = now }
            if hidden, now.timeIntervalSince(clearSince!) >= showDelay, sinceToggle > 0.2 {
                log("show")
                setHidden(false, at: now)
            }
        }
    }

    private func setHidden(_ hidden: Bool, at now: Date) {
        Dock.autohide = hidden
        lastToggle = now
        onChange?()
    }

    private func measuredFrame() -> CGRect? {
        guard let raw = Dock.accessibilityFrame() else { return Dock.estimatedFrame() }
        return Dock.normalized(raw, edge: Dock.edge) ?? dockFrame ?? Dock.estimatedFrame()
    }

    /// Names of the apps with a normal window over `area` on the current Space.
    private func coveringApps(of area: CGRect) -> [String] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let infos = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let focusedPID = NSWorkspace.shared.frontmostApplication?.processIdentifier

        var names: [String] = []
        for info in infos {
            // Layer 0 is ordinary app windows; menus, panels, the menu bar,
            // the Dock itself and overlays live on other layers.
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 40, bounds.height >= 40
            else { continue }
            let owner = info[kCGWindowOwnerName as String] as? String ?? "?"
            if owner == "Dock" || owner == "Window Server" { continue }
            if mode == .focusedApp, pid != focusedPID { continue }

            let overlap = bounds.intersection(area)
            if overlap.width >= 1, overlap.height >= 1, !names.contains(owner) {
                names.append(owner)
            }
        }
        return names
    }

    private func log(_ message: @autoclosure () -> String) {
        guard debug else { return }
        let stamp = String(format: "%.2f", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1000))
        print("[ShyDock \(stamp)] \(message())")
        fflush(stdout)
    }
}
