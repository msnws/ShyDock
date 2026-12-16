# ShyDock

A menu bar app that gives the macOS Dock Ubuntu's "intellihide": the Dock stays
visible until a window overlaps it, slides away while it's covered, and comes
back once nothing covers it. You can still reveal it by pushing the pointer to
its edge while it's hidden.

## Build and run

```bash
./build.sh            # builds build/ShyDock.app
./build.sh run        # builds and runs it here, logging each hide/show
./build.sh install    # copies it to /Applications (or ~/Applications) and opens it
```

Only the Xcode Command Line Tools are needed. No Xcode project.

## Using it

The menu bar icon shows an up arrow while the Dock is out and a down arrow
while ShyDock has hidden it. From its menu you can:

- **Hide Dock When Covered**: pause or resume. Pausing puts your own auto-hide
  setting back.
- **Hide When Covered By**: *Any Window*, or only *Windows of the Focused App*
  (Ubuntu offers both).
- **Allow Accessibility for Exact Dock Size…**: optional, see below.
- **Open at Login**

Quitting ShyDock restores the auto-hide setting you had before it started.

## How it works

- It lists the normal on-screen windows with `CGWindowListCopyWindowInfo` and
  checks whether any of them overlap the Dock. That needs no Screen Recording
  permission, since it only reads window bounds and owners.
- It checks at three speeds: 5 times a second when you're idle, 20 while the
  pointer moves or anything changes, and every display frame (120 Hz) while
  the mouse button is down or a window is moving. It also checks right away on
  app switches and Space changes. Idle, that's about 0.5% of one core.
- **Hiding** happens the moment a window touches the Dock. A window moving
  toward the Dock hides it about 60 ms early, judging from its speed, so the
  Dock is already sliding away when the window arrives.
- **Showing** happens the moment the area is clear and windows have stopped
  moving, or right away when a window is moving clearly away from the Dock. A
  window that's fading out (macOS's close animation) already counts as gone.
  Only slow movement near the Dock waits for the area to stay clear for
  150 ms, so dragging along its edge doesn't make it flicker.
- It hides and shows the Dock by switching auto-hide with the Dock's own
  `CoreDockSetAutoHideEnabled` (private, the same call System Settings makes),
  so you get the normal slide animation with no Dock restart. If that call
  ever goes away it falls back to AppleScript through System Events.

### Measuring it

```bash
Tools/measure.sh 5
```

This runs the built app with logging, moves a test window onto and off the
Dock in four ways (gliding in, gliding out, jumping in, closing), and prints how
long ShyDock took to react to each. Your Dock slides in and out while it runs.
Latest results (a negative number means the Dock hid before the window reached it):

| Scenario | Before | Now |
|---|---|---|
| Window glides onto the Dock (hide) | 57 ms | −89 ms |
| Window jumps onto the Dock (hide) | 62 ms | 17 ms |
| Window glides off the Dock (show) | 329 ms | 47 ms |
| Window closes (show) | 478 ms | 21 ms |

Running the app with `SHYDOCK_DEBUG=1` (or `./build.sh run`) logs each hide
and show, the checking speed, and how long checks take.

### The Dock's size and Accessibility

Without Accessibility permission, ShyDock treats the **whole edge strip** the
Dock reserves as the Dock. A window near that edge hides it even if it's beyond
the end of a short Dock. With Accessibility allowed, ShyDock reads the Dock's
real frame and hides only when a window actually overlaps it. It re-measures
whenever the Dock is visible, so it keeps up as apps are added or removed.

The build is signed ad-hoc unless you have an Apple Development or Developer ID
certificate (or set `SIGN_IDENTITY`). With ad-hoc signing macOS treats each
rebuild as a new app, so you'll need to allow Accessibility again after
rebuilding.

## If Swift builds fail with "redefinition of module 'SwiftBridging'"

Some Command Line Tools installs leave a stale
`/Library/Developer/CommandLineTools/usr/include/swift/module.modulemap`
next to `bridging.modulemap`. `build.sh` notices it and hides it from the
compiler without changing anything on disk. To fix it for good:

```bash
sudo rm /Library/Developer/CommandLineTools/usr/include/swift/module.modulemap
```

## Files

- `Sources/Dock.swift`: toggles auto-hide; finds the Dock's edge and frame
- `Sources/Intellihide.swift`: the window-overlap watcher and hide/show logic
- `Sources/AppDelegate.swift`: menu bar item, settings, restoring on quit
- `Tools/measure.sh`, `Tools/testwindow.swift`, `Tools/latency.py`: the reaction-time test
