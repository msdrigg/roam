"""Export flat views from the visionOS Reality scene hosted by Xcode."""
import json
from pathlib import Path
import subprocess
import time
import uuid


def simctl(*args):
    return subprocess.check_output(
        ["xcrun", "simctl", "--set", "previews", *args], text=True
    ).strip()


def preview_directory(model):
    devices = json.loads(simctl("list", "devices", "booted", "-j"))["devices"]
    matches = [device["udid"] for runtime, group in devices.items() if ".xrOS-" in runtime
               for device in group if device["name"] == model]
    if len(matches) != 1:
        raise RuntimeError(f"Expected one Xcode preview simulator for {model}, found {matches}")
    return Path(simctl("get_app_container", matches[0], "com.msdrigg.roam", "data")) / "tmp"


def snapshot(directory, key, theme):
    page, fixture = key.split("-")
    token = str(uuid.uuid4()).upper()
    request = dict(id=token, page=page, fixture=fixture, theme=theme)
    temp = directory / f"roam-{token}.tmp"
    temp.write_text(json.dumps(request))
    command = directory / "roam-request.json"
    temp.replace(command)
    image = directory / f"roam-{token}.png"
    error = image.with_suffix(".error")
    deadline = time.monotonic() + 20
    try:
        while time.monotonic() < deadline:
            if image.exists():
                return image
            if error.exists():
                raise RuntimeError(error.read_text())
            time.sleep(.1)
        raise RuntimeError(f"No fresh visionOS frame for {key} in the Xcode preview session")
    finally:
        command.unlink(missing_ok=True)
        error.unlink(missing_ok=True)


def open_canvas(bridge, catalog):
    try:
        bridge.canvas(dict(sourceFilePath=catalog, previewDefinitionIndexInFile=3, timeout=480))
    except RuntimeError as error:
        # A hosted scene can keep running after the static snapshot deadline.
        if not any(reason in str(error) for reason in ("NoStaticPreviews", "UpdateTimedOutError")):
            raise
        print("Requesting frames directly from Xcode's hosted visionOS scene", flush=True)
    return preview_directory(bridge.destination)
