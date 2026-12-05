"""Capture macOS App Store screenshots from Roam windows on the host Mac.

Each state launches the host-built Debug Roam.app with its launch arguments,
waits for it to settle, and grabs only Roam's own windows with
`screencapture -o -l <id>`, so nothing else on the desktop is ever captured.
The windows land on the real display for a few seconds per state. Roam is
killed after every state. The menu bar state needs one click on Roam's menu
bar item, see `capture_menubar`.

The captures are not 2880x1800: `scripts/frame_screenshots.py` places them on
the App Store canvas. The calling terminal needs Screen Recording permission.
"""

import json
import os
import plistlib
import shutil
import subprocess
import tempfile
import time

from tart_screenshots import build_roam_app

HELPER_SOURCE = r"""
import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

let args = CommandLine.arguments
switch args[1] {
case "windows":
    let pid = Int32(args[2])!
    let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    let out = info.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == pid }.map { w in
        [
            "id": w[kCGWindowNumber as String] ?? 0,
            "name": w[kCGWindowName as String] ?? "",
            "layer": w[kCGWindowLayer as String] ?? 0,
            "bounds": w[kCGWindowBounds as String] ?? [:],
        ]
    }
    print(String(data: try! JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
case "compose":
    // compose <out.png> <gap px> <in.png>... : side by side, top aligned.
    let gap = Int(args[3])!
    let images = args[4...].map { NSImage(contentsOfFile: $0)!.cgImage(forProposedRect: nil, context: nil, hints: nil)! }
    let width = images.map(\.width).reduce(0, +) + gap * (images.count - 1)
    let height = images.map(\.height).max()!
    let ctx = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    var x = 0
    for image in images {
        ctx.draw(image, in: CGRect(x: x, y: height - image.height, width: image.width, height: image.height))
        x += image.width + gap
    }
    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[2]))
case "region":
    // region <out.png> <pid> <x> <y> <w> <h>: points, top-origin. Composites
    // only the wallpaper, the menu bar and the windows of <pid>, so desktop
    // icons, widgets and other apps never appear.
    let pid = Int32(args[3])!
    let rect = CGRect(x: Double(args[4])!, y: Double(args[5])!, width: Double(args[6])!, height: Double(args[7])!)
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let display = content.displays.first { $0.displayID == CGMainDisplayID() }!
        let keep = content.windows.filter { w in
            let owner = w.owningApplication
            return owner?.processID == pid
                || w.title == "Menubar" || w.title == "Wallpaper" || w.title == "Display 1 Backstop"
        }
        let config = SCStreamConfiguration()
        let mode = CGDisplayCopyDisplayMode(CGMainDisplayID())!
        let scale = Double(mode.pixelWidth) / Double(mode.width)
        config.sourceRect = rect
        config.width = Int(rect.width * scale)
        config.height = Int(rect.height * scale)
        config.showsCursor = false
        config.captureResolution = .best
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(display: display, including: keep), configuration: config)
        let rep = NSBitmapImageRep(cgImage: image)
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[2]))
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(1)
        }
        done.signal()
    }
    done.wait()
default:
    exit(2)
}
"""

_HELPER: str | None = None
_APP_PATH: str | None = None


def _helper() -> str:
    global _HELPER
    if _HELPER is None:
        work = tempfile.mkdtemp(prefix="roam-mac-capture-")
        src = os.path.join(work, "helper.swift")
        with open(src, "w") as f:
            f.write(HELPER_SOURCE)
        binary = os.path.join(work, "helper")
        subprocess.run(["swiftc", "-O", src, "-o", binary], check=True)
        _HELPER = binary
    return _HELPER


def _app_path() -> str:
    global _APP_PATH
    if _APP_PATH is None:
        _APP_PATH = build_roam_app()
    return _APP_PATH


def _windows(pid: int) -> list[dict]:
    out = subprocess.run(
        [_helper(), "windows", str(pid)], capture_output=True, text=True, check=True
    ).stdout
    return json.loads(out)


def _pick(windows: list[dict], kind: str) -> dict | None:
    """The window for one capture kind. Each state opens at most one window
    besides the main one."""
    def area(w: dict) -> float:
        return w["bounds"]["Width"] * w["bounds"]["Height"]

    normal = [w for w in windows if w["layer"] == 0 and w["bounds"]["Height"] > 100]
    if kind == "main":
        named = [w for w in normal if w["name"] == "Roam"]
        return max(named or normal, key=area, default=None)
    if kind in ("shortcuts", "settings"):
        # Titles other than the main window's are localized.
        others = [w for w in normal if w["name"] != "Roam"]
        return max(others, key=area, default=None)
    raise ValueError(kind)


# The Debug build shares the release app's container, so its window and split
# view frames would overwrite the ones the developer's own copy saved.
PREFS_DOMAIN = os.path.expanduser(
    "~/Library/Containers/com.msdrigg.roam/Data/Library/Preferences/com.msdrigg.roam"
)
LAYOUT_PREFIXES = ("NSWindow Frame", "NSSplitView Subview Frames")


def _layout_prefs() -> dict:
    proc = subprocess.run(["defaults", "export", PREFS_DOMAIN, "-"], capture_output=True)
    if proc.returncode != 0:
        return {}
    prefs = plistlib.loads(proc.stdout)
    return {k: v for k, v in prefs.items() if k.startswith(LAYOUT_PREFIXES)}


def _restore_layout_prefs(saved: dict) -> None:
    current = _layout_prefs()
    for key in current.keys() - saved.keys():
        subprocess.run(["defaults", "delete", PREFS_DOMAIN, key], check=False)
    for key, value in saved.items():
        if current.get(key) == value:
            continue
        if isinstance(value, list):
            subprocess.run(["defaults", "write", PREFS_DOMAIN, key, "-array", *value], check=False)
        else:
            subprocess.run(["defaults", "write", PREFS_DOMAIN, key, str(value)], check=False)


def _grab(window: dict, dest: str) -> None:
    subprocess.run(
        ["screencapture", "-o", "-x", "-l", str(window["id"]), dest], check=True
    )


def capture_state(
    launch_args: list[str],
    kinds: list[str],
    dest_png: str,
    locale: str,
    settle: float,
) -> bool:
    """Launch Roam for one state and write its window capture to `dest_png`.
    Several kinds are composited side by side."""
    app = _app_path()
    binary = os.path.join(app, "Contents", "MacOS", "Roam")
    args = [
        "open", "-n", "-F", "-W", "-a", app, "--args",
        "-AppleLanguages",
        f"({locale})",
        "-AppleLocale",
        locale.replace("-", "_"),
        "-ApplePersistenceIgnoreState",
        "YES",
        *launch_args,
    ]
    saved_prefs = _layout_prefs()
    proc = subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    work = tempfile.mkdtemp(prefix="roam-mac-state-")
    pid = None
    try:
        time.sleep(settle)
        found = subprocess.run(["pgrep", "-n", "-f", binary], capture_output=True, text=True)
        if not found.stdout.strip():
            print("  Warning: Roam did not start")
            return False
        pid = int(found.stdout.strip())
        # A second `open` of the same bundle activates it. The app cannot
        # take focus for itself, and an inactive window draws the remote dimmed.
        subprocess.run(["open", "-a", app], check=False)
        time.sleep(2.0)
        windows = _windows(pid)
        parts = []
        for i, kind in enumerate(kinds):
            window = _pick(windows, kind)
            if window is None:
                print(f"  Warning: no {kind} window (saw {windows})")
                return False
            part = os.path.join(work, f"{i}.png")
            _grab(window, part)
            parts.append(part)
        if len(parts) == 1:
            shutil.move(parts[0], dest_png)
        else:
            subprocess.run([_helper(), "compose", dest_png, "48", *parts], check=True)
        return True
    finally:
        if pid is not None:
            subprocess.run(["kill", "-9", str(pid)], check=False)
        proc.wait(timeout=30)
        _restore_layout_prefs(saved_prefs)
        shutil.rmtree(work, ignore_errors=True)


def _report_path() -> str:
    # The app is sandboxed, so the report goes to its own container.
    return os.path.expanduser(
        "~/Library/Containers/com.msdrigg.roam/Data/tmp/menubar-report.json"
    )


def capture_menubar(
    launch_args: list[str],
    dest_png: str,
    locale: str,
    click_timeout: float = 600.0,
) -> bool:
    """Launch Roam with its menu bar item, wait for someone to click the item
    open, then capture the right end of the real menu bar with the dropped
    down remote beneath it. The app cannot open its own item on macOS 27 (the
    status item belongs to another process), so the click is manual or comes
    from a UI automation tool. Prints `READY` with the item's position."""
    app = _app_path()
    binary = os.path.join(app, "Contents", "MacOS", "Roam")
    report = _report_path()
    if os.path.exists(report):
        os.remove(report)
    args = [
        "open", "-n", "-F", "-W", "-a", app, "--args",
        "-AppleLanguages", f"({locale})",
        "-AppleLocale", locale.replace("-", "_"),
        "-ApplePersistenceIgnoreState", "YES",
        "-showMenuBar", "YES",
        "-MenuBarExtraReportPath", report,
        "-OpenMenuBarExtra",
        *launch_args,
    ]
    saved_prefs = _layout_prefs()
    proc = subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    pid = None
    try:
        deadline = time.time() + 30
        while not os.path.exists(report) and time.time() < deadline:
            time.sleep(0.5)
        found = subprocess.run(["pgrep", "-n", "-f", binary], capture_output=True, text=True)
        if not os.path.exists(report) or not found.stdout.strip():
            print("  Warning: Roam did not start or wrote no menu bar report")
            return False
        pid = int(found.stdout.strip())
        with open(report) as f:
            info = json.load(f)
        icon, display = info["iconFrame"], info["displayFrame"]
        # AppKit reports bottom-origin points; screencapture takes top-origin.
        icon_x = icon["x"]
        icon_top = display["height"] - icon["y"] - icon["height"]
        subprocess.run(["open", "-a", app], check=False)
        print(
            f"READY: click the Roam menu bar item at "
            f"({icon_x + icon['width'] / 2:.0f}, {icon_top + icon['height'] / 2:.0f}) points",
            flush=True,
        )

        popover = None
        deadline = time.time() + click_timeout
        while popover is None and time.time() < deadline:
            for w in _windows(pid):
                b = w["bounds"]
                # The remote drops down under the item; the app's own menus do not.
                under_item = b["X"] <= icon_x + icon["width"] / 2 <= b["X"] + b["Width"]
                if under_item and b["Height"] > 200 and b["Y"] < icon_top + icon["height"] + 40:
                    popover = b
            time.sleep(0.3)
        if popover is None:
            print("  Warning: the menu bar remote was not opened in time")
            return False
        time.sleep(1.5)

        # Anchored at the top so the menu bar shows, 16:10 like the App Store
        # canvas, and wide enough to keep the item and its neighbours.
        bottom = popover["Y"] + popover["Height"] + 40
        height = min(bottom, display["height"])
        width = min(height * 1.6, display["width"])
        center = (min(icon_x, popover["X"]) + max(icon_x + icon["width"], popover["X"] + popover["Width"])) / 2
        left = max(0, min(center - width / 2, display["width"] - width))
        subprocess.run(
            [_helper(), "region", dest_png, str(pid), f"{left:.0f}", "0", f"{width:.0f}", f"{height:.0f}"],
            check=True,
        )
        return True
    finally:
        if pid is not None:
            subprocess.run(["kill", "-9", str(pid)], check=False)
        proc.wait(timeout=30)
        _restore_layout_prefs(saved_prefs)
        if os.path.exists(report):
            os.remove(report)
