import argparse
import atexit
import fcntl
import os
from pathlib import Path
import subprocess
import sys
import time

from display import display
from xcode import CACHE, CATALOG, ROOT, Xcode

COMMON = "home remote apps settings debugging device add messages about"
LARGE = COMMON + " edit shortcuts tips audio pairing picker card"
PAGES = {
    "ios": LARGE + " keyboard icons gestures touchpad pager sidebar",
    "vision": LARGE + " keyboard",
    "mac": LARGE + " cli menu info compact standard wide",
    "watch": COMMON + " controls picker limited help empty watch",
}
HOUSEHOLDS = ["roku", "apple", "mixed"]


def selections(value, choices):
    values = choices if value == "all" else value.split(",")
    if not set(values) <= set(choices) or len(values) != len(set(values)):
        raise ValueError(f"Choose distinct items from {', '.join(choices)}")
    return values


def targets(args):
    for device in args.device.split(","):
        platform = "ios"
        if device == "mac":
            platform = "mac"
        elif device == "watch" or device.startswith("Apple Watch"):
            platform = "watch"
        elif device == "vision" or device.startswith("Apple Vision"):
            platform = "vision"
        if args.source:
            name = f"{Path(args.source).stem}-{args.index}-{args.group or 0}"
            yield platform, device, [(name, args.index, args.group, args.source)]
        else:
            pages = PAGES[platform].split()
            requests = [(f"{page}-{fixture}", HOUSEHOLDS.index(fixture), pages.index(page), CATALOG)
                        for fixture in selections(args.fixture, HOUSEHOLDS)
                        for page in selections(args.page, pages)]
            yield platform, device, requests


def revision():
    paths = [ROOT / "Roam.xcodeproj/project.pbxproj", ROOT / "Vars.xcconfig"]
    for directory in ("Roam", "Shared", "RoamWatch", "RoamWidgets", "AppIcons", "LocalPackages"):
        for parent, dirs, files in os.walk(ROOT / directory):
            dirs[:] = [d for d in dirs if d not in (".build", "build", ".git", ".swiftpm", "__pycache__")]
            paths.extend(Path(parent) / f for f in files if not f.startswith("."))
    result = {}
    for path in paths:
        try:
            result[path] = path.stat().st_mtime_ns
        except FileNotFoundError:
            continue
    return result


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("page", nargs="?", default="home", help="page, comma-separated pages or all")
    parser.add_argument("--fixture", default="mixed", help="roku, apple, mixed, a comma-separated subset or all")
    parser.add_argument("--device", default="iphone", help="iphone, ipad, mac, watch, vision, simulator name, or comma-separated devices")
    parser.add_argument("--theme", choices=["dark", "light"])
    parser.add_argument("--source", help="Xcode project path of a component with its own #Preview")
    parser.add_argument("--index", type=int, default=0, help="zero-based #Preview definition for --source")
    parser.add_argument("--group", type=int, help="zero-based argument index for --source")
    parser.add_argument("--list", action="store_true")
    parser.add_argument("--watch", action="store_true")
    parser.add_argument("--rex-session", help="Rex session name or ID when the agent lacks REX_BLOCK")
    parser.add_argument("--no-display", action="store_true")
    args = parser.parse_args()
    if args.list:
        for platform, pages in PAGES.items():
            print(platform, pages)
        return
    if args.source and (args.page != "home" or args.fixture != "mixed"):
        parser.error("Use --source for a component or a page and --fixture for the catalog")
    try:
        jobs = list(targets(args))
    except ValueError as error:
        parser.error(str(error))
    CACHE.mkdir(parents=True, exist_ok=True)
    bridge = None
    after_edit = False
    while True:
        before = revision() if args.watch else None
        try:
            files = []
            with (CACHE / "xcode.lock").open("a") as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    print("Waiting for the current Xcode preview to finish", flush=True)
                    fcntl.flock(lock, fcntl.LOCK_EX)
                if bridge is None:
                    bridge = Xcode()
                    atexit.register(bridge.close)
                for platform, device, requests in jobs:
                    bridge.select(platform, device)
                    for request in requests:
                        files.append(bridge.render(*request, args.theme, after_edit))
            if not args.no_display:
                display(files, args.rex_session)
            print("Ready", flush=True)
        except (RuntimeError, subprocess.SubprocessError) as error:
            if not args.watch:
                raise
            print(error, file=sys.stderr, flush=True)
        if not args.watch:
            return
        while True:
            time.sleep(.7)
            if revision() != before:
                after_edit = True
                time.sleep(1.2)
                break


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
    except (RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
