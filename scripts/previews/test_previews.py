import base64
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch

from display import display, graphics, grid, pan
from render import main, selections
import vision
from xcode import Xcode


class ViewerTests(unittest.TestCase):
    def test_zoomed_pan_keys_and_wheel(self):
        center = [.5, .5]
        self.assertFalse(pan("w", 1, center))
        for key in ("W", "a", "\033[<64;2;3M", "\033[<68;2;3M", "k", "h"):
            self.assertTrue(pan(key, 2, center))
        self.assertEqual(center, [.25, .25])
        for key in ("s", "D", "\033[<65;2;3M", "\033[<69;2;3M"):
            self.assertTrue(pan(key, 2, center))
        self.assertEqual(center, [.5, .5])
        self.assertFalse(pan("\033[<0;2;3M", 2, center))
        self.assertTrue(pan("\033[<66;2;3M", 4, center))
        self.assertEqual(center, [.4375, .5])
        self.assertTrue(pan("\033[<67;2;3M", 4, center))
        self.assertEqual(center, [.5, .5])

    @patch.dict(os.environ, {}, clear=True)
    @patch("display.subprocess.run")
    def test_opens_preview_outside_rex(self, run):
        display(["a.png", "b.png"])
        run.assert_called_once_with(["open", "-g", "-a", "Preview", "a.png", "b.png"], check=True)

    @patch.dict(os.environ, {"REX_BLOCK": "editor"})
    @patch("display.subprocess.check_output")
    @patch("display.subprocess.run")
    def test_reuses_right_pane(self, run, output):
        with tempfile.TemporaryDirectory() as folder, patch("display.CACHE", Path(folder)):
            output.side_effect = ['{"columns":128}', '{"block_ids":["viewer"]}']
            run.return_value.returncode = 0
            display(["a.png"])
            self.assertIn("--split=right", output.call_args.args[0])
            display(["b.png"])
            self.assertEqual(output.call_count, 2)
            self.assertEqual(json.loads(next(Path(folder).glob("*.json")).read_text()), ["b.png"])

    def test_narrow_pane_stacks(self):
        self.assertEqual(grid(3, os.terminal_size((48, 44)), .5), 1)
        self.assertEqual(grid(3, os.terminal_size((184, 68)), .5), 2)

    def test_kitty_crop_and_chunks(self):
        png = bytes(range(256)) * 40
        packets = list(graphics(png, 4, 28, 12, "x=1,y=2,w=60,h=50,"))
        self.assertIn(b"i=4,c=28,r=12,C=1,x=1,y=2,w=60,h=50,", packets[0])
        chunks = []
        for i, packet in enumerate(packets):
            params, data = packet[:-2].split(b";")
            self.assertTrue(params.endswith(b"m=0" if i == len(packets)-1 else b"m=1"))
            self.assertLessEqual(len(data), 4096)
            chunks.append(data)
        self.assertEqual(base64.b64decode(b"".join(chunks)), png)

    def test_fixture_order(self):
        self.assertEqual(selections("apple,roku", ["roku", "apple", "mixed"]), ["apple", "roku"])
        with self.assertRaises(ValueError):
            selections("apple,apple", ["apple"])


class VisionTests(unittest.TestCase):
    @patch("vision.preview_directory")
    def test_static_export_failure_can_leave_a_live_scene(self, directory):
        bridge = Mock(destination="Apple Vision Pro")
        for error in ("UpdateTimedOutError", "NoStaticPreviews"):
            bridge.canvas.side_effect = RuntimeError(error)
            self.assertEqual(vision.open_canvas(bridge, "Catalog.swift"), directory.return_value)
        for error in ("CrashReportError", "CompileDylibError", "AppLaunchTimeoutError"):
            bridge.canvas.side_effect = RuntimeError(error)
            with self.assertRaisesRegex(RuntimeError, error):
                vision.open_canvas(bridge, "Catalog.swift")
        self.assertEqual(directory.call_count, 2)

    def test_only_accepts_a_matching_frame(self):
        with tempfile.TemporaryDirectory() as folder:
            directory = Path(folder)
            (directory / "roam-old.png").write_bytes(b"stale")

            def respond(_):
                command = json.loads((directory / "roam-request.json").read_text())
                self.assertEqual(command["page"], "remote")
                self.assertEqual(command["fixture"], "apple")
                self.assertEqual(command["theme"], "dark")
                (directory / f"roam-{command['id']}.png").write_bytes(b"fresh")

            with patch("vision.time.sleep", side_effect=respond):
                result = vision.snapshot(directory, "remote-apple", "dark")
            self.assertEqual(result.read_bytes(), b"fresh")
            self.assertFalse((directory / "roam-request.json").exists())

    def test_no_frame_is_an_error(self):
        with tempfile.TemporaryDirectory() as folder, patch("vision.time.monotonic", side_effect=[0, 21]):
            with self.assertRaisesRegex(RuntimeError, "No fresh visionOS frame"):
                vision.snapshot(Path(folder), "home-mixed", None)
            self.assertFalse((Path(folder) / "roam-request.json").exists())


class PreviewTests(unittest.TestCase):
    @patch("render.sys.argv", ["render.py", "card", "--device", "mac", "--watch"])
    @patch("render.time.sleep")
    @patch("render.revision", side_effect=[1, 2, 2, KeyboardInterrupt])
    @patch("render.Xcode")
    @patch("render.display")
    def test_watcher_refreshes_same_session(self, show, bridge, revision, sleep):
        with tempfile.TemporaryDirectory() as folder, patch("render.CACHE", Path(folder)):
            bridge.return_value.render.return_value = "card.png"
            with self.assertRaises(KeyboardInterrupt):
                main()
            bridge.assert_called_once()
            self.assertEqual([c.args[-1] for c in bridge.return_value.render.call_args_list], [False, True])
            self.assertEqual(show.call_count, 2)
            show.assert_called_with(["card.png"], None)

    def test_uses_rendered_device_for_output(self):
        with tempfile.TemporaryDirectory() as folder, patch("xcode.CACHE", Path(folder)):
            bridge = Xcode.__new__(Xcode)
            bridge.destination = "iPad Pro (M4)"
            snapshot = Path(folder) / "image.png"
            snapshot.write_bytes(b"screen")
            bridge.call = Mock(return_value={"previewSnapshotPath": str(snapshot),
                                             "renderedDestination": {"deviceModelName": "iPad Pro (M5)"}})
            path = bridge.render("card", 0, None, "Card.swift")
            self.assertEqual(path.parent.parent.name, "iPad Pro (M5)")


    def test_canvas_crash_does_not_relaunch(self):
        with tempfile.TemporaryDirectory() as folder, patch("xcode.CACHE", Path(folder)):
            bridge = Xcode.__new__(Xcode)
            bridge.destination = "iPad"
            bridge.call = Mock(side_effect=RuntimeError("CrashReportError"))
            with self.assertRaisesRegex(RuntimeError, "CrashReportError"):
                bridge.render("card", 0, None, "Card.swift")
            bridge.call.assert_called_once()

    @patch("xcode.time.sleep")
    def test_stale_frame_after_edit(self, sleep):
        with tempfile.TemporaryDirectory() as folder, patch("xcode.CACHE", Path(folder)):
            bridge = Xcode.__new__(Xcode)
            bridge.destination = "iPhone"
            target = Path(folder) / "xcode/iPhone/default/card.png"
            target.parent.mkdir(parents=True)
            target.write_bytes(b"before")
            fresh = Path(folder) / "updated.png"
            fresh.write_bytes(b"after")
            bridge.call = Mock(side_effect=[{"previewSnapshotPath": str(p)} for p in [target, fresh]])
            bridge.render("card", 0, None, "Card.swift", after_edit=True)
            sleep.assert_called_once()
            self.assertEqual(target.read_bytes(), b"after")


if __name__ == "__main__":
    unittest.main()
