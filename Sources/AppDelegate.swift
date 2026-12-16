import AppKit
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let intellihide = Intellihide()
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let defaults = UserDefaults.standard

    /// The user's own auto-hide setting from before ShyDock took over,
    /// put back when ShyDock is paused or quits.
    private var originalAutohide = false

    private var enabled: Bool {
        get { defaults.object(forKey: "enabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "enabled") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        replaceOlderCopies()

        // If ShyDock was quit uncleanly last time, the saved value is the real
        // preference; the Dock's current state may be one ShyDock left behind.
        if let saved = defaults.object(forKey: "originalAutohide") as? Bool {
            originalAutohide = saved
        } else {
            originalAutohide = Dock.autohide
            defaults.set(originalAutohide, forKey: "originalAutohide")
        }

        intellihide.mode = Intellihide.Mode(rawValue: defaults.string(forKey: "mode") ?? "") ?? .allWindows
        intellihide.onChange = { [weak self] in self?.updateIcon() }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menu.delegate = self
        statusItem.menu = menu

        if !AXIsProcessTrusted() && !defaults.bool(forKey: "askedForAccessibility") {
            defaults.set(true, forKey: "askedForAccessibility")
            promptForAccessibility()
        }

        if enabled { intellihide.start() }
        updateIcon()
    }

    /// Two copies would fight over the Dock. The newest one wins (handy when
    /// running a fresh build), so ask any older copy to quit, which puts the
    /// Dock back to the user's setting, and wait for it before starting.
    private func replaceOlderCopies() {
        guard let id = Bundle.main.bundleIdentifier else { return }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .filter { $0 != NSRunningApplication.current }
        guard !others.isEmpty else { return }
        others.forEach { $0.terminate() }
        let deadline = Date().addingTimeInterval(3)
        while others.contains(where: { !$0.isTerminated }), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        restoreDock()
        defaults.removeObject(forKey: "originalAutohide")
    }

    private func restoreDock() {
        intellihide.stop()
        if Dock.autohide != originalAutohide { Dock.autohide = originalAutohide }
    }

    // MARK: - Status item

    private func updateIcon() {
        guard let button = statusItem?.button else { return }
        let name: String
        if !intellihide.isRunning { name = "dock.rectangle" }
        else if Dock.autohide { name = "dock.arrow.down.rectangle" }
        else { name = "dock.arrow.up.rectangle" }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "ShyDock")
        image?.isTemplate = true
        button.image = image
        button.appearsDisabled = !intellihide.isRunning
        if image == nil { button.title = "SD" }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let status: String
        if !intellihide.isRunning {
            status = "Paused: the Dock follows your own setting"
        } else if intellihide.overlappingApps.isEmpty {
            status = "Dock shown: nothing covers it"
        } else {
            status = "Dock hidden: covered by \(intellihide.overlappingApps.joined(separator: ", "))"
        }
        let statusLine = NSMenuItem(title: status, action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())

        let toggle = NSMenuItem(title: "Hide Dock When Covered", action: #selector(toggleEnabled), keyEquivalent: "")
        toggle.state = intellihide.isRunning ? .on : .off
        toggle.target = self
        menu.addItem(toggle)

        let modeHeader = NSMenuItem(title: "Hide When Covered By", action: nil, keyEquivalent: "")
        let modeMenu = NSMenu()
        for mode in Intellihide.Mode.allCases {
            let item = NSMenuItem(title: mode.title, action: #selector(selectMode(_:)), keyEquivalent: "")
            item.representedObject = mode.rawValue
            item.state = intellihide.mode == mode ? .on : .off
            item.target = self
            modeMenu.addItem(item)
        }
        modeHeader.submenu = modeMenu
        menu.addItem(modeHeader)

        menu.addItem(.separator())

        if !AXIsProcessTrusted() {
            let ax = NSMenuItem(title: "Allow Accessibility for Exact Dock Size…",
                                action: #selector(openAccessibility), keyEquivalent: "")
            ax.target = self
            menu.addItem(ax)
        }

        let login = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        login.target = self
        menu.addItem(login)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit ShyDock", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    // MARK: - Actions

    @objc private func toggleEnabled() {
        enabled.toggle()
        if enabled {
            originalAutohide = Dock.autohide
            defaults.set(originalAutohide, forKey: "originalAutohide")
            intellihide.start()
        } else {
            restoreDock()
        }
        updateIcon()
    }

    @objc private func selectMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = Intellihide.Mode(rawValue: raw) else { return }
        intellihide.mode = mode
        defaults.set(raw, forKey: "mode")
    }

    @objc private func openAccessibility() {
        promptForAccessibility()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    private func promptForAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't change Open at Login"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
}
