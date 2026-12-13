---
name: roam-preview
description: Render, inspect, and iterate on Roam SwiftUI views, sheets, and components with Xcode previews. Use for visual design work, Roku and Apple TV fixtures, mixed households, or live preview panes in Rex.
---

# Roam SwiftUI previews

Run from the Roam repo root on macOS with Xcode 27. The renderer uses Xcode's
`RenderPreview` through `xcrun mcpbridge`. Xcode may prompt for permission
to open this workspace. Check `xcrun mcp-server status` for current access.
Allow the CLI access to Xcode and the local GUI outside a restricted shell.
Xcode runs the SwiftUI canvas in a preview process on the selected Mac or
simulator. The renderer never installs or relaunches the user's app. It
switches the Xcode workspace scheme and destination when necessary. Xcode
controls recompilation, which can include most of the target after an edit.

## Preferred display

**Use one interactive Kitty graphics pane in Rex** for design work and demos.
Keep the editor focused and reuse the SwiftUI pane across iterations. Pass
the images together so the user can compare them or zoom into one. The
renderer opens the pane on the right, or below when the source terminal
has fewer than 100 columns. Narrow previews stack vertically.

Preserve `REX_BLOCK` when available. If the agent runs through a daemon
without it and the user is in Rex, identify the current session with
`rex ls` and pass `--rex-session` on every render. For example, in session
`roam`, compare the same Apple TV at three Mac window sizes with

```sh
python3 scripts/previews/render.py compact,standard,wide --device mac --fixture apple --rex-session roam --watch
```

Focus the pane to use its controls. Click or tap an image to enlarge it
and again to return to the grid on clients that forward terminal mouse
events. The footer buttons also accept clicks. Keyboard controls work
without touch support.

| Key | Action |
| --- | --- |
| `1` to `9` | Select an image |
| `p` / `n` | Previous / next, including images beyond the visible grid |
| `+` / `-` | Zoom the image from 1× to 8× |
| `W A S D` | Pan up, left, down, right while zoomed in |
| Scroll / Shift + scroll | Pan vertically / horizontally on clients that forward wheel events |
| `h j k l` | Pan left, down, up, right |
| `z` | Toggle full-window Rex zoom |
| `g` | Return to the grid |
| Ctrl-C in the viewer | Close the preview pane |

Outside Rex, let the renderer open the images in macOS Preview. Reserve
`--no-display` for unattended checks. Leave the pane visible after stopping
the render watcher.

## Iteration

1. Run `python3 scripts/previews/render.py --list` to find the page. Choose
   the target device and fixture relevant to the edit.
2. Start a long-running terminal command, for example
   `python3 scripts/previews/render.py remote --device iphone --fixture apple --watch`.
   Keep the handle so you can read updates and stop it with Ctrl-C.
3. Wait for **Ready**. Open the printed PNG paths with your image-viewing tool
   (for example `view_image`). Inspect the actual image for clipping, contrast,
   spacing, missing fixtures and loading indicators. The user's display and
   the agent's image input are separate.
4. Edit one component. Wait for a new successful render and inspect the
   updated file after each iteration. If an error appears, the last image may
   be stale. Fix the error and save again. Stop the watcher when finished.
5. Check other affected fixtures or sizes, for example
   `python3 scripts/previews/render.py home,settings --device ipad --fixture all`.
   Review the images and report what you saw.

Use `roku`, `apple`, `mixed` (default, Roku primary), or `all` for fixtures.
Use `iphone`, `ipad`, `mac`, `watch`, `vision` or a simulator name for
`--device`. Use `--theme light` or `--theme dark` for appearance.
For a component's own macro, supply its Xcode project navigator path and
zero-based macro number, for example
`python3 scripts/previews/render.py --source Roam/Roam/Views/NotificationBanner.swift --index 0 --watch`.
`--group` selects a zero-based argument in a parameterized preview.

Comma-separated lists work for pages, fixtures, and devices. Start with one
page and one device for quick edits. Xcode builds preview dependencies on
a cold start and may recompile after changes. Keep the same destination
warm. Use `--device iphone,ipad` to compare hosts and `--fixture roku,apple`
to compare TV types. Mixed uses Roku as the selected TV. Device-specific
flows such as Apple TV pairing always show the relevant device type.

For visionOS use catalog pages, for example
`python3 scripts/previews/render.py home,settings --device vision --fixture all --watch`.
Xcode hosts a Reality scene and can report `NoStaticPreviews` or miss its
five-second update deadline even while that scene runs. The tool opens
the fourth macro in PreviewCatalog.swift and requests each page from that
scene. Keep this macro at index 3. Each request needs a matching fresh PNG.
These are flat window captures without the spatial surroundings. Keep
`drawHierarchy(in:afterScreenUpdates:)` for capture. Rendering the layer
directly shifts scaled symbols such as the power icon. For a custom
visionOS component add a catalog case. Arbitrary `--source` macros
still depend on Xcode's static export support.

If the renderer says it is waiting for another preview, check the existing
job before starting another one. The workspace is shared. Keep full app
builds separate from preview runs to avoid locking Xcode's build database.
A cold destination may take several minutes. If the request times out,
inspect the Xcode error, free space and simulator state before retrying.
If a simulator starts showing crash dialogs, stop the watcher and inspect
the relevant crash report before launching another preview. Compare the
simulator ID with `xcrun simctl --set previews list devices booted` so you
can distinguish a preview from a normal simulator or installed Mac app.
Use the report's `coalitionName` and `captureTime` in
`~/Library/Logs/DiagnosticReports`. The dialog can appear minutes later.
Check `xcrun simctl list devices` for IDs outside the preview set.
If Apple services are crashing on a preview device, pause simulator runs.
Avoid looping over failed launches.
A printed PNG path is a completed snapshot. Check that the last image is
fresh even when the previous one still appears in Rex.

For Mac toolbar or minimum-size changes, also verify a running Debug window
when testing the full app. Xcode hosts a view in its own window. It does
not inherit the scene's toolbar style or window constraints from RoamApp.
Compare the glass inset and bottom of the sidebar at minimum height.

The three preview groups in `Shared/Views/PreviewCatalog.swift` share page
constructors with debug fixtures. Keep the page order in the renderer aligned
with the platform's `PreviewPage.allCases`. For a new component, add a local
`#Preview` or a catalog case if it needs the household environment.
Use the volatile preview database and seed first-frame values before the
snapshot. Xcode can capture before a SwiftUI `.task` finishes.
