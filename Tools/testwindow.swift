// Test helper: opens a window over the Dock's edge, then moves it away.
// usage: testwindow <seconds-over-dock> <seconds-away>
import AppKit
let args = CommandLine.arguments
let over = Double(args.count > 1 ? args[1] : "3") ?? 3
let away = Double(args.count > 2 ? args[2] : "3") ?? 3
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let screen = NSScreen.screens[0].frame
let edge = (UserDefaults(suiteName: "com.apple.dock")?.string(forKey: "orientation")) ?? "bottom"
let size = CGSize(width: 400, height: 300)
let overRect: CGRect
switch edge {
case "left": overRect = CGRect(x: screen.minX, y: screen.midY - 150, width: size.width, height: size.height)
case "right": overRect = CGRect(x: screen.maxX - size.width, y: screen.midY - 150, width: size.width, height: size.height)
default: overRect = CGRect(x: screen.midX - 200, y: screen.minY, width: size.width, height: size.height)
}
let w = NSWindow(contentRect: overRect, styleMask: [.titled], backing: .buffered, defer: false)
w.title = "ShyDock test window"
w.setFrame(overRect, display: true)
w.orderFrontRegardless()
print("window over dock at \(overRect)"); fflush(stdout)
DispatchQueue.main.asyncAfter(deadline: .now() + over) {
  w.setFrame(CGRect(x: screen.midX - 200, y: screen.midY - 150, width: 400, height: 300), display: true)
  print("window moved to center"); fflush(stdout)
  DispatchQueue.main.asyncAfter(deadline: .now() + away) { exit(0) }
}
app.run()
