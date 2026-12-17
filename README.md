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
./build.sh cert       # once: a signing certificate, so Accessibility survives rebuilds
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
Starting a second copy (say, a fresh build) quits the first one.

## How it works

- It lists the normal on-screen windows with `CGWindowListCopyWindowInfo` and
  checks whether any of them overlap the Dock. That needs no Screen Recording
  permission, since it only reads window bounds and owners.
- It checks at three speeds: 5 times a second when you're idle, 20 while you
  move the pointer, click, or anything changes, and every display frame
  (120 Hz) while a window is moving near the Dock. It also checks right away
  on app switches and Space changes. Idle, that's about 0.5% of one core, and
  about 1% while you move the pointer.
- **Hiding** happens the moment a window touches the Dock.
- **Showing** happens the moment the area is clear and windows have stopped
  moving, or right away when a window is moving clearly away from the Dock. A
  window that's fading out (macOS's close animation) already counts as gone.
  Only slow movement near the Dock waits for the area to stay clear for
  150 ms, so dragging along its edge doesn't make it flicker.
- **Fill, Zoom, tiling and edge-resizing** go past the Dock. While the Dock
  is shown, macOS keeps a strip clear for it, and all of these stop at that
  strip, so the window ends up pressed against the Dock without covering it.
  ShyDock treats that as covering:
  - When macOS fills, zooms or tiles a window against the strip, the Dock
    hides while the animation is still running. macOS then re-fills tiled
    windows out to the screen edge by itself. A window it doesn't re-fill
    (classic Zoom in many apps) gets stretched there through Accessibility.
  - Resizing: an app reads the strip once, on the first movement of an edge
    drag, and holds the edge to it for the rest of that drag, even if the
    Dock hides. So the Dock stays put while you drag, however far away you
    started, and when the pointer pushes past the held edge into the strip,
    ShyDock carries the edge along with the pointer through Accessibility
    (`EdgeCarrier`). The window runs over the Dock, and the Dock hides as it
    does. Pull back out and the edge comes with you; the Dock returns. Without
    Accessibility the Dock still hides at that point and stays hidden after
    you let go, so the next drag goes through.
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
Latest results (median of 5 runs):

| Scenario | First version | Now |
|---|---|---|
| Window glides onto the Dock (hide) | 57 ms | 11 ms |
| Window jumps onto the Dock (hide) | 62 ms | 30 ms |
| Window glides off the Dock (show) | 329 ms | 27 ms |
| Window closes (show) | 478 ms | 34 ms |

Running the app with `SHYDOCK_DEBUG=1` (or `./build.sh run`) logs each hide
and show, the checking speed, and how long checks take.

### The Dock's size and Accessibility

Without Accessibility permission, ShyDock treats the **whole edge strip** the
Dock reserves as the Dock. A window near that edge hides it even if it's beyond
the end of a short Dock. With Accessibility allowed, ShyDock reads the Dock's
real frame and hides only when a window actually overlaps it. It re-measures
whenever the Dock changes size, so it keeps up as apps are added or removed.
Accessibility also lets it stretch a zoomed window past the Dock and carry a
dragged edge over it.

When you run ShyDock from a terminal (`./build.sh run`), macOS checks the
terminal's Accessibility permission, not ShyDock's. Opened as an app, ShyDock
needs its own.

macOS ties the permission to whatever signed the app. A build signed ad-hoc
counts as a new app every time, so you'd have to allow Accessibility again
after each rebuild. Run `./build.sh cert` once to avoid that. It adds a
self-signed certificate, "ShyDock Local Signing", to your login keychain, and
from then on every build signs with it and keeps the permission. Then allow
Accessibility one last time: remove the old ShyDock entry with −, and add the
app with +.

- The certificate isn't trusted system-wide, and doesn't need to be. Its
  private key can't be exported.
- macOS asks once for your login password so codesign can use the key. Click
  **Always Allow**: Allow, or pressing Return, lasts only one signing.
- As with any signing certificate on your Mac, a program running as you could
  use it through codesign, sign itself as ShyDock, and get its permission.
- To remove it: `security delete-identity -c "ShyDock Local Signing"`.

Builds sign with `SIGN_IDENTITY` if it's set, then this certificate, then an
Apple Development or Developer ID certificate if you have one, and ad-hoc
otherwise.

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
- `Sources/EdgeCarrier.swift`: carries a dragged window edge past the Dock
- `Sources/WindowMover.swift`: stretches filled or zoomed windows past the Dock
- `Sources/AppDelegate.swift`: menu bar item, settings, restoring on quit
- `Tools/measure.sh`, `Tools/testwindow.swift`, `Tools/latency.py`: the reaction-time test
