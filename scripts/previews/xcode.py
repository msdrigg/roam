"""Keep one Xcode MCP session alive across edits."""
import json
import shutil
import subprocess
import struct
import tempfile
import time
from pathlib import Path

import vision

ROOT = Path(__file__).resolve().parents[2]
CACHE = ROOT / "build/previews"
CATALOG = "Roam/Shared/Views/PreviewCatalog.swift"


def empty_window(path):
    # A Mac canvas can finish with just the title bar during a window resize.
    with tempfile.TemporaryDirectory() as folder:
        bmp = Path(folder) / "check.bmp"
        subprocess.run(["sips", "-z", "96", "96", "-s", "format", "bmp", path, "--out", bmp],
                       check=True, stdout=subprocess.DEVNULL)
        data = bmp.read_bytes()
    offset = struct.unpack_from("<I", data, 10)[0]
    stride = struct.unpack_from("<H", data, 28)[0] // 8
    rows = [data[offset + (96*y+4)*stride:offset + (96*y+92)*stride] for y in range(14, 82)]
    return all(row == rows[0][:stride] * 88 for row in rows)


class Xcode:
    def __init__(self):
        self.proc = subprocess.Popen(["xcrun", "mcpbridge"], stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, text=True)
        self.serial = 0
        self.request("initialize", {"protocolVersion": "2025-03-26", "capabilities": {},
                                    "clientInfo": {"name": "RoamPreviews", "version": "1"}})
        self.request("notifications/initialized", {})
        info = self.call("XcodeOpenWorkspace", path=str(ROOT / "Roam.xcodeproj"))
        self.workspace = info["workspaceIdentifier"]

    def close(self):
        self.proc.terminate()
        self.proc.wait()

    def request(self, method, params):
        message = {"jsonrpc": "2.0", "method": method, "params": params}
        self.serial += 1
        if method != "notifications/initialized":
            message["id"] = self.serial
        self.proc.stdin.write(json.dumps(message) + "\n")
        self.proc.stdin.flush()
        if "id" not in message:
            return
        for line in self.proc.stdout:
            reply = json.loads(line)
            if reply.get("id") == self.serial:
                if "error" in reply:
                    raise RuntimeError(reply["error"])
                return reply["result"]
        raise RuntimeError("Xcode bridge disconnected. Check xcrun mcp-server status")

    def call(self, name, **params):
        if hasattr(self, "workspace"):
            params["workspaceIdentifier"] = self.workspace
        reply = self.request("tools/call", {"name": name, "arguments": params})
        content = reply.get("structuredContent")
        if reply.get("isError") or not content:
            raise RuntimeError("\n".join(item.get("text", "") for item in reply["content"]))
        if content.get("errors"):
            raise RuntimeError(content["errors"])
        return content

    def select(self, platform, device):
        self.vision_directory = None
        scheme = "RoamWatch" if platform == "watch" else "Roam"
        current = self.call("XcodeListRunDestinations")
        if current["activeSchemeName"] != scheme:
            self.call("XcodeSwitchScheme", schemeName=scheme)
            current = self.call("XcodeListRunDestinations")
        titles = [d["displayTitle"] for d in current["destinations"]
                  if d["isEligible"] and (d["isSimulator"] or d["displayTitle"] == "My Mac")]
        prefix = {"iphone": "iPhone", "ipad": "iPad", "watch": "Apple Watch",
                  "vision": "Apple Vision", "mac": "My Mac"}.get(device)
        candidates = [t for t in titles if t.startswith(prefix)] if prefix else [t for t in titles if t == device]
        if not candidates:
            raise RuntimeError(f"Choose an Xcode destination from {titles}")
        self.destination = current["activeDestinationDisplayTitle"]
        if self.destination not in candidates:
            self.destination = candidates[0]
            self.call("XcodeSwitchRunDestination", displayTitle=self.destination)
        print(f"Xcode {scheme} on {self.destination}", flush=True)

    def canvas(self, params):
        # A newly opened workspace can report destinations before its packages are ready.
        for delay in (1, 2, 4, 8, 16, 0):
            try:
                return self.call("RenderPreview", **params)
            except RuntimeError as error:
                if not delay or "Waiting for packages to load" not in str(error):
                    raise
                print("Waiting for Xcode packages", flush=True)
                time.sleep(delay)

    def render(self, key, definition, group, source, theme=None, after_edit=False):
        start = time.monotonic()
        if (self.destination.startswith("Apple Vision") and source == CATALOG
                and group is not None and key.count("-") == 1):
            if self.vision_directory is None:
                self.vision_directory = vision.open_canvas(self, CATALOG)
            path = CACHE / "xcode" / self.destination / (theme or "default") / (key + ".png")
            path.parent.mkdir(parents=True, exist_ok=True)
            snapshot = vision.snapshot(self.vision_directory, key, theme)
            try:
                if empty_window(snapshot):
                    raise RuntimeError(f"Empty visionOS canvas for {key}")
                temp = path.with_suffix(".tmp.png")
                shutil.copyfile(snapshot, temp)
                temp.replace(path)
            finally:
                snapshot.unlink(missing_ok=True)
            print(path, f"({time.monotonic()-start:.1f}s)", flush=True)
            return path
        params = dict(sourceFilePath=source, previewDefinitionIndexInFile=definition, timeout=480)
        if group is not None:
            params["previewCanvasControlOverrides"] = {"groupItemIndex": group}
        if theme:
            params["previewVariantOverrides"] = {"Color Scheme": theme.title() + " Appearance"}
        for attempt in range(2):
            result = self.canvas(params)
            if not result.get("previewSnapshotPath"):
                raise RuntimeError(result)
            if source == CATALOG and "-" in key:
                items = result.get("supportedCanvasControlOverrides", {}).get("groupItems", [])
                if not any(i["index"] == group and i["title"] == key.split("-")[0] for i in items):
                    raise RuntimeError(f"Unexpected Xcode page for {key}. Check PAGES against {items}")
            model = result.get("renderedDestination", {}).get("deviceModelName") or self.destination
            if model != self.destination and getattr(self, "last_model", None) != model:
                print(f"Xcode rendered on {model} for destination {self.destination}", flush=True)
            self.last_model = model
            folder = CACHE / "xcode" / model / (theme or "default")
            folder.mkdir(parents=True, exist_ok=True)
            file = folder / (key + ".png")
            snapshot = Path(result["previewSnapshotPath"])
            if self.destination == "My Mac" and source == CATALOG and empty_window(snapshot):
                if attempt:
                    raise RuntimeError(f"Empty Mac canvas for {key}")
                continue
            # The bridge can return the old canvas before Xcode processes an external save.
            if not (after_edit and attempt == 0 and file.exists() and
                    time.monotonic() - start < 4 and file.read_bytes() == snapshot.read_bytes()):
                break
            time.sleep(1.5)
        temp = file.with_suffix(".tmp.png")
        if snapshot.suffix.lower() == ".png":
            shutil.copyfile(snapshot, temp)
        else:
            subprocess.run(["sips", "-s", "format", "png", snapshot, "--out", temp],
                           check=True, stdout=subprocess.DEVNULL)
        temp.replace(file)
        print(file, f"({time.monotonic()-start:.1f}s)", flush=True)
        return file
