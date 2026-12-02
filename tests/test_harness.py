import base64
import threading
import time
import fcntl
from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import pty
import runpy
import select
import subprocess
import sys
import tempfile
import unittest
from urllib.request import urlopen
from urllib.error import HTTPError
from unittest.mock import patch

CLI = Path(__file__).resolve().parents[1] / "agent-eyes"


class WarmFrameTest(unittest.TestCase):
    def test_two_requests_share_worker_and_get_distinct_frames(self):
        capture = runpy.run_path(str(CLI))["warm_frame"]
        with tempfile.TemporaryDirectory() as tmp:
            def serve(folder):
                with (folder / "worker.lock").open("a") as lock:
                    fcntl.flock(lock, fcntl.LOCK_EX)
                    previous = None
                    for _ in range(2):
                        deadline = time.monotonic() + 3
                        while time.monotonic() < deadline:
                            try:
                                token, angle = (folder / "request").read_bytes().split(maxsplit=1)
                            except FileNotFoundError:
                                continue
                            if token != previous:
                                break
                            time.sleep(0.005)
                        else:
                            return
                        capture.__globals__["write_atomic"](folder / "frame.jpg", token + angle)
                        previous = token

            workers = []
            def launch(command, **kwargs):
                worker = threading.Thread(target=serve, args=(command[-2],))
                workers.append(worker)
                worker.start()

            with patch.dict(capture.__globals__, BUILD=Path(tmp)), patch.object(subprocess, "run", launch):
                self.assertEqual(capture("bench", 90), b"90")
                self.assertEqual(capture("bench", 180, zoom=2, mode="motion"), b"180 2 motion")
                self.assertEqual(len(workers), 1)
                workers[0].join(3)


class ViewerTest(unittest.TestCase):
    def test_browser_preview_serves_fresh_frames_and_recovers(self):
        script = """
import runpy, sys
main = runpy.run_path(sys.argv[1])["main"]
def capture(operation, selector, rotation, zoom, mode):
    assert (operation, selector, rotation, zoom, mode) == ("frame", "bench", 90, 2, "motion")
    result = next(replies)
    if isinstance(result, Exception):
        raise result
    return result
replies = iter([OSError("camera busy"), b"first", b"second"])
main.__globals__["camera"] = capture
sys.argv = ["agent-eyes", "--camera", "bench", "--rotate", "90", "--zoom", "1.5", "--mode", "motion", "view", "--listen-port", "0"]
sys.exit(main())
"""
        with subprocess.Popen([sys.executable, "-c", script, str(CLI)], stdout=subprocess.PIPE,
                              text=True) as viewer:
            try:
                self.assertTrue(select.select([viewer.stdout], [], [], 5)[0])
                url = viewer.stdout.readline().strip().split()[-1]
                with urlopen(url, timeout=3) as page:
                    self.assertIn(b'value="1.5"', page.read())
                with urlopen(url + "?zoom=2", timeout=3) as page:
                    self.assertIn(b'value="2.0"', page.read())
                with self.assertRaises(HTTPError) as failure:
                    urlopen(url + "frame.jpg?zoom=2", timeout=3)
                with failure.exception as reply:
                    self.assertEqual(reply.code, 503)
                    self.assertIn(b"camera busy", reply.read())
                for expected in (b"first", b"second"):
                    with urlopen(url + "frame.jpg?zoom=2", timeout=3) as reply:
                        self.assertEqual(reply.headers["Content-Type"], "image/jpeg")
                        self.assertEqual(reply.read(), expected)
            finally:
                viewer.terminate()


class RotationTest(unittest.TestCase):
    def test_persistent_quarter_turns_and_absolute_angle(self):
        with tempfile.TemporaryDirectory() as folder:
            def rotate(*turn):
                main = runpy.run_path(str(CLI))["main"]
                prefs = {"ROTATION_FILE": Path(folder) / "prefs" / "rotation"}
                output = io.StringIO()
                with patch.dict(main.__globals__, prefs), patch.object(sys, "argv", [str(CLI), "rotate", *turn]):
                    with redirect_stdout(output):
                        self.assertEqual(main(), 0)
                return json.loads(output.getvalue())["clockwise_degrees"]

            self.assertEqual(rotate(), 270)
            self.assertEqual(rotate("right"), 0)
            self.assertEqual(rotate(), 0)
            self.assertEqual(rotate("left"), 270)
            self.assertEqual(rotate("180"), 180)
            self.assertEqual(rotate("left"), 90)


class AgentSessionTest(unittest.TestCase):
    def test_command_reply_lock_and_error_recovery(self):
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        args = [CLI, "--port", os.ttyname(slave), "--read-time", "0.3", "--eol", "crlf"]
        with subprocess.Popen(args + ["session"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              text=True) as session:
            try:
                session.stdin.write('{"id":1,"op":"send","command":"NEXT"}\n')
                session.stdin.flush()
                self.assertTrue(select.select([master], [], [], 3)[0])
                self.assertEqual(os.read(master, 100), b"NEXT\r\n")
                os.write(master, b"\xffOK")
                response = json.loads(session.stdout.readline())
                self.assertTrue(response["sent"] and response["ok"])
                self.assertEqual(response["id"], 1)
                self.assertEqual(base64.b64decode(response["serial"]["base64"]), b"\xffOK")

                other = subprocess.run(args + ["read"], capture_output=True, timeout=3)
                self.assertNotEqual(other.returncode, 0)
                self.assertIn("owns", json.loads(other.stderr)["error"])

                session.stdin.write('not-json\n{"id":2,"op":"read","read_time":0}\n')
                session.stdin.flush()
                self.assertFalse(json.loads(session.stdout.readline())["ok"])
                self.assertEqual(json.loads(session.stdout.readline()),
                                 {"id": 2, "ok": True, "serial": {"bytes": 0, "text": ""}})
            finally:
                session.stdin.close()
                session.wait(timeout=3)

    def test_output_between_calls_is_returned_not_dropped(self):
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        args = [CLI, "--port", os.ttyname(slave), "--read-time", "0.3"]
        with subprocess.Popen(args + ["session"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              text=True) as session:
            try:
                session.stdin.write('{"id":1,"op":"read","read_time":0}\n')
                session.stdin.flush()
                json.loads(session.stdout.readline())
                os.write(master, b"log between calls\n")
                session.stdin.write('{"id":2,"op":"send","command":"GO"}\n')
                session.stdin.flush()
                self.assertTrue(select.select([master], [], [], 3)[0])
                self.assertEqual(os.read(master, 100), b"GO\n")
                os.write(master, b"REPLY")
                response = json.loads(session.stdout.readline())
                self.assertEqual(response["serial_before"]["text"], "log between calls\n")
                self.assertEqual(response["serial"]["text"], "REPLY")
            finally:
                session.stdin.close()
                session.wait(timeout=3)

    def test_invalid_port_is_a_machine_readable_error(self):
        run = subprocess.run([CLI, "--port", __file__, "send", "TEST"], capture_output=True)
        self.assertNotEqual(run.returncode, 0)
        self.assertEqual(run.stdout, b"")
        self.assertFalse(json.loads(run.stderr)["ok"])


if __name__ == "__main__":
    unittest.main()
