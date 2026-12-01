import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

CLI = Path(__file__).resolve().parent.parent / "session-call"
# Stands in for `agent-eyes session`: answers each request with its id and a one-byte frame.
FAKE = ("import sys,json\n"
        "for l in sys.stdin:\n"
        " r=json.loads(l); print(json.dumps({'id':r['id'],'ok':True,'echo':r,'frame':{'base64':'QQ=='}}),flush=True)")


class SessionCallTest(unittest.TestCase):
    def test_start_call_stop(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = dict(os.environ, AGENT_EYES_SESSION_DIR=tmp)
            run = lambda *a: subprocess.run([sys.executable, str(CLI), *a], env=env, capture_output=True, text=True, timeout=30)
            self.assertEqual(run("start", sys.executable, "-u", "-c", FAKE).returncode, 0)
            try:
                for rid in (1, 2):
                    out = run("step", "CMD:KEY NEXT", "--settle", "2", "-o", f"{tmp}/f.jpg")
                    self.assertEqual(out.returncode, 0, out.stderr)
                    reply = json.loads(out.stdout)
                    self.assertEqual(reply["id"], rid)
                    self.assertEqual(reply["echo"], {"id": rid, "op": "step", "command": "CMD:KEY NEXT", "settle": 2.0})
                    self.assertEqual(Path(reply["frame"]).read_bytes(), b"A")
            finally:
                self.assertEqual(run("stop").returncode, 0)
            self.assertNotEqual(run("frame").returncode, 0)


if __name__ == "__main__":
    unittest.main()
