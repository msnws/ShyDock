// Test helper for ShyDock: moves a window onto and off the Dock and logs, with
// timestamps, exactly when it did so, so ShyDock's reaction time can be measured.
//
// usage: testwindow [trials]
//
// Each trial runs four scenarios:
//   drag-in    the window glides from the middle of the screen onto the Dock
//              over 250 ms, like a quick drag
//   drag-out   it glides back off the Dock
//   jump-in    it jumps onto the Dock in one step
//   close      it disappears, like Cmd-W
//
// Output lines: "<epoch> <event> <x> <y> <w> <h>" in global top-left
// coordinates (the same space ShyDock logs its Dock frame in).
import AppKit

let trials = Int(CommandLine.arguments.dropFirst().first ?? "3") ?? 3
let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let screen = NSScreen.screens[0].frame
let edge = UserDefaults(suiteName: "com.apple.dock")?.string(forKey: "orientation") ?? "bottom"
let size = CGSize(width: 400, height: 300)
let away = CGRect(x: screen.midX - 200, y: screen.midY - 150, width: size.width, height: size.height)
let onDock: CGRect = {
    switch edge {
    case "left": return CGRect(x: screen.minX, y: screen.midY - 150, width: size.width, height: size.height)
    case "right": return CGRect(x: screen.maxX - size.width, y: screen.midY - 150, width: size.width, height: size.height)
    default: return CGRect(x: screen.midX - 200, y: screen.minY, width: size.width, height: size.height)
    }
}()

let window = NSWindow(contentRect: away, styleMask: [.titled], backing: .buffered, defer: false)
window.title = "ShyDock test window"

func log(_ event: String) {
    let f = window.frame
    let topLeftY = screen.height - f.maxY
    print(String(format: "%.4f %@ %.0f %.0f %.0f %.0f",
                 Date().timeIntervalSince1970, event, f.minX, topLeftY, f.width, f.height))
    fflush(stdout)
}

func place(_ rect: CGRect, _ event: String) {
    window.setFrame(rect, display: true)
    CATransaction.flush()
    log(event)
}

/// Moves the window from `from` to `to` in 120 Hz steps over `duration`.
func glide(from: CGRect, to: CGRect, duration: Double, event: String, then: @escaping () -> Void) {
    let steps = Int(duration * 120)
    var i = 0
    Timer.scheduledTimer(withTimeInterval: 1.0 / 120, repeats: true) { timer in
        i += 1
        let t = Double(i) / Double(steps)
        let eased = 1 - pow(1 - t, 2)
        let rect = CGRect(x: from.minX + (to.minX - from.minX) * eased,
                          y: from.minY + (to.minY - from.minY) * eased,
                          width: size.width, height: size.height)
        place(rect, event)
        if i >= steps { timer.invalidate(); then() }
    }
}

func after(_ seconds: Double, _ block: @escaping () -> Void) {
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: block)
}

func runTrial(_ n: Int) {
    guard n < trials else { exit(0) }
    place(away, "reset")
    window.orderFrontRegardless()
    after(1.2) {
        glide(from: away, to: onDock, duration: 0.25, event: "drag-in") {
            after(1.2) {
                glide(from: onDock, to: away, duration: 0.25, event: "drag-out") {
                    after(1.2) {
                        place(onDock, "jump-in")
                        after(1.2) {
                            window.orderOut(nil)
                            log("close")
                            after(1.2) { runTrial(n + 1) }
                        }
                    }
                }
            }
        }
    }
}

runTrial(0)
app.run()
