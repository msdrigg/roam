import base64
import hashlib
import json
import math
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import re
import select
import termios
import tty

from xcode import CACHE

REX = shutil.which("rex") or "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"


def display(files, session=None):
    anchor = os.environ.get("REX_BLOCK")
    if session:
        info = json.loads(subprocess.check_output([REX, "session", "inspect", session, "--json"]))
        window = next(w for w in info["windows"] if w["window_id"] == info["active_window_id"])
        anchor = window["focused_block_id"]
        if not anchor:
            raise RuntimeError(f"No focused Rex pane in {session}")
    if not anchor:
        subprocess.run(["open", "-g", "-a", "Preview", *files], check=True)
        return
    name = hashlib.sha256(anchor.encode()).hexdigest()[:16]
    for existing in CACHE.glob("*.pane"):
        if existing.read_text() == anchor:
            name = existing.stem
            break
    manifest = CACHE / f"{name}.json"
    temp = manifest.with_suffix(".tmp")
    temp.write_text(json.dumps(list(map(str, files))))
    temp.replace(manifest)
    pane = manifest.with_suffix(".pane")
    if pane.exists() and not subprocess.run(
        [REX, "block", "inspect", pane.read_text(), "--json"], capture_output=True
    ).returncode:
        return
    size = json.loads(subprocess.check_output([REX, "block", "call", "-b", anchor, "size"]))
    direction = "below" if size["columns"] < 100 else "right"
    result = subprocess.check_output([
        REX, "split", "-b", anchor, f"--split={direction}", "--focus=false", "--label", "SwiftUI",
        "--json", "--shell=none", "--", sys.executable, Path(__file__).resolve(), manifest])
    pane.write_text(json.loads(result)["block_ids"][0])


def graphics(png, image_id, columns, rows, crop=""):
    data = base64.b64encode(png)
    for i in range(0, len(data), 4096):
        chunk = data[i:i + 4096]
        params = f"a=T,f=100,i={image_id},c={columns},r={rows},C=1,{crop}" if i == 0 else ""
        yield f"\033_G{params}q=2,m={int(i+4096 < len(data))};".encode() + chunk + b"\033\\"


def grid(count, size, cell):
    if size.columns < 80:
        return 1
    return min(count, size.columns // 40,
               max(1, round(math.sqrt(count * size.columns * cell / size.lines))))


def pan(key, zoom, center):
    if zoom <= 1:
        return False
    if key.startswith("\033[<"):
        button = int(key[3:].split(";")[0])
        if not key.endswith("M") or button not in (64, 65, 66, 67, 68, 69):
            return False
        # SGR wheel events, including Shift + vertical wheel for horizontal pan.
        key = "wsadad"[button - 64]
    direction = {"w": "k", "a": "h", "s": "j", "d": "l"}.get(key.lower(), key)
    if direction not in ("h", "j", "k", "l"):
        return False
    axis = int(direction in "jk")
    edge = .5 / zoom
    delta = (.25 if direction in "jl" else -.25) / zoom
    center[axis] = min(1 - edge, max(edge, center[axis] + delta))
    return True


def draw(paths, size, selected, zoom, center):
    import fcntl
    rows, cols, width, height = struct.unpack("HHHH", fcntl.ioctl(1, termios.TIOCGWINSZ, bytes(8)))
    cell = width * rows / (height * cols) if all((width, height, cols, rows)) else .5
    columns = grid(len(paths), size, cell) if selected is None else 1
    w = size.columns // columns
    capacity = columns * max(1, (size.lines - 1) // 6)
    shown = paths[:capacity] if selected is None else [paths[selected]]
    h = max(1, (size.lines - 1) // math.ceil(len(shown) / columns) - 1)
    out = sys.stdout.buffer
    out.write(b"\033_Ga=d,d=A,q=2;\033\\\033[2J")
    multiple = len({p.parent for p in paths}) > 1
    for index, path in enumerate(shown):
        data = path.read_bytes()
        iw, ih = struct.unpack(">II", data[16:24])
        ratio = iw / ih / cell
        c, r = max(1, min(w, round(h * ratio))), max(1, min(h, round(w / ratio)))
        crop = ""
        if zoom > 1:
            cw, ch = iw // zoom, ih // zoom
            left = max(0, min(iw - cw, round(center[0] * iw - cw / 2)))
            top = max(0, min(ih - ch, round(center[1] * ih - ch / 2)))
            crop = f"x={left},y={top},w={cw},h={ch},"
        x, y = index % columns * w + 1, index // columns * (h + 1) + 1
        label = path.stem + (" / " + path.parent.parent.name if multiple else "")
        prefix = f"{index+1} " if selected is None else f"{selected+1}/{len(paths)} {zoom}x "
        hint = "  WASD / scroll" if zoom > 1 and w >= 32 else ""
        title = ((prefix + label)[:w-len(hint)] + hint).center(w)
        out.write(f"\033[{y};{x}H{title}\033[{y+1};{x+(w-c)//2}H".encode())
        for packet in graphics(data, index + 1, c, r, crop):
            out.write(packet)
    labels = ("p Prev", "n Next", "g Grid", "z Full", "+", "-") if size.columns >= 42 else "pngz+-"
    for i, label in enumerate(labels):
        start = math.ceil(i * size.columns / 6)
        end = math.ceil((i + 1) * size.columns / 6)
        out.write(f"\033[{size.lines};{start+1}H{label.center(end-start)}".encode())
    out.flush()
    return columns, w, h + 1, len(shown)


def watch(manifest):
    last = None
    selected = None
    zoom, center = 1, [.5, .5]
    saved = termios.tcgetattr(0)
    tty.setcbreak(0)
    sys.stdout.write("\033[?1049h\033[?25l\033[?1000h\033[?1006h")
    sys.stdout.flush()
    try:
        while True:
            size = shutil.get_terminal_size()
            state = manifest.stat().st_mtime_ns, size, selected, zoom, tuple(center)
            if last != state:
                paths = [Path(s) for s in json.loads(manifest.read_text())]
                if selected is not None and selected >= len(paths):
                    selected, zoom, center = None, 1, [.5, .5]
                columns, w, h, count = draw(paths, size, selected, zoom, center)
                last = state
            if not select.select([0], [], [], .3)[0]:
                continue
            data = os.read(0, 1024).decode(errors="ignore")
            if not data:
                return
            for key in re.findall(r"\x1b\[<\d+;\d+;\d+[Mm]|\x1b\[[ABCD]|.", data):
                if pan(key, zoom, center):
                    continue
                if key.startswith("\033[<"):
                    if not key.startswith("\033[<0;") or not key.endswith("M"):
                        continue
                    x, y = [int(v)-1 for v in key[5:-1].split(";")]
                    if y == size.lines - 1:
                        key = "pngz+-"[min(5, x * 6 // size.columns)]
                    elif selected is not None:
                        key = "g"
                    else:
                        index = y // h * columns + x // w
                        if index < count:
                            selected = index
                        continue
                if key == "z":
                    subprocess.run([REX, "zoom", "-b", os.environ["REX_BLOCK"]], capture_output=True)
                elif key in ("g", "0", "\033"):
                    selected, zoom, center = None, 1, [.5, .5]
                elif key in ("n", "p", " ", "\033[C", "\033[D"):
                    step = -1 if key in ("p", "\033[D") else 1
                    selected = ((selected if selected is not None else (-1 if step == 1 else 0)) + step) % len(paths)
                    zoom, center = 1, [.5, .5]
                elif key in "123456789" and int(key) <= len(paths):
                    selected, zoom, center = int(key) - 1, 1, [.5, .5]
                elif key in "+=-":
                    selected = selected or 0
                    zoom = max(1, zoom // 2) if key == "-" else min(8, zoom * 2)
                    if zoom == 1:
                        center = [.5, .5]
    finally:
        termios.tcsetattr(0, termios.TCSADRAIN, saved)
        sys.stdout.write("\033[?1006l\033[?1000l\033[?25h\033[?1049l")


if __name__ == "__main__":
    try:
        watch(Path(sys.argv[1]))
    except KeyboardInterrupt:
        pass
