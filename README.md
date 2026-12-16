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

- Every 150 ms (and right away on app switches and Space changes) it lists the
  normal on-screen windows with `CGWindowListCopyWindowInfo` and checks whether
  any of them intersect the Dock's area. That needs no Screen Recording
  permission, since it only reads window bounds and owners.
- It hides and shows the Dock by switching auto-hide with the Dock's own
  `CoreDockSetAutoHideEnabled` (private, the same call System Settings makes),
  so you get the normal slide animation with no Dock restart. If that call
  ever goes away it falls back to AppleScript through System Events.
- It waits until the area has been clear for 0.25 s before showing the Dock,
  so it doesn't flicker while a window is dragged along the edge.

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

## Note on this Mac's Command Line Tools

This Command Line Tools install has a stale
`/Library/Developer/CommandLineTools/usr/include/swift/module.modulemap`
next to `bridging.modulemap`, and that makes every Swift build fail with
"redefinition of module 'SwiftBridging'". `build.sh` hides the stale file from
the compiler without changing anything on disk. To fix it for good:

```bash
sudo rm /Library/Developer/CommandLineTools/usr/include/swift/module.modulemap
```

## Files

- `Sources/Dock.swift`: toggles auto-hide; finds the Dock's edge and frame
- `Sources/Intellihide.swift`: the window-overlap watcher and hide/show logic
- `Sources/AppDelegate.swift`: menu bar item, settings, restoring on quit
- `Tools/testwindow.swift`: test helper that opens a window over the Dock, then moves it away
