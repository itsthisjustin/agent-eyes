# Agent Eyes

Use the IPEVO document camera to observe the physical display on Atlas, send a command to the ESP32 over USB serial, and give the resulting JPEG to an agent's image viewer. The same executable works in a local shell or a noninteractive SSH session.

Agents opening this repository can follow the bench workflow and starter prompt in [AGENTS.md](AGENTS.md).

## Optical feedback in one command

On Atlas, run these from `/Volumes/EXT/GitHub/agent-eyes`.

```sh
./agent-eyes devices
./agent-eyes frame -o before.jpg
./agent-eyes --read-time 1 step 'CMD:SCREENSHOT' -o after.jpg 2>serial.json
```

Open `after.jpg` in your agent's image viewer. The example requests the connected reader's framebuffer and photographs the physical display. For a test that changes the screen, replace `CMD:SCREENSHOT` with a command implemented by the firmware under test. Button names and navigation commands depend on that firmware. Use `--settle 2` before `step` to allow two extra seconds for a slow e-paper refresh.

From another machine with SSH access to the logged-in Atlas account, stream the image directly to the caller. Use your configured SSH hostname in place of `atlas`.

```sh
ssh -T atlas '/Volumes/EXT/GitHub/agent-eyes/agent-eyes frame' > before.jpg
ssh -T atlas "/Volumes/EXT/GitHub/agent-eyes/agent-eyes --read-time 1 step 'CMD:SCREENSHOT'" > after.jpg 2>serial.json
```

Check the exit status before opening a redirected file. A remote `-o` path writes on Atlas. For dynamically generated commands use the JSON session below so command text travels over stdin without shell quoting.

## Setup and device selection

The host requires macOS 14 or later, Python 3.9+, and Xcode Command Line Tools with a macOS 14+ SDK. The harness uses the Python standard library and builds a small Swift AVFoundation app into `.build/` on its first camera operation. Camera operations launch it in the logged-in Mac user's desktop session. The SSH client only needs an SSH connection.

1. Plug in and power the devices. Run `./agent-eyes devices` for camera names/IDs, Camera authorization status and candidate USB callout ports.
2. On first use, run `./agent-eyes authorize` and click **Allow** on the Mac desktop. If access was denied, enable **Agent Eyes Camera** in **System Settings → Privacy & Security → Camera**. Rebuilding the helper may prompt again.
3. With one camera and one USB serial port, selection is automatic. To select explicitly, put `--camera 'IPEVO V4K'` and/or `--port /dev/cu.usbmodem31201` before the subcommand. The corresponding environment variables are `AGENT_EYES_CAMERA` and `AGENT_EYES_PORT`. USB port names can change after reconnecting.

## Adjust the camera orientation

If the photo is sideways, turn the image and check a fresh frame.

```sh
./agent-eyes rotate right
./agent-eyes frame -o preview.jpg
```

Use `rotate left` for a counterclockwise turn. Run `rotate` alone to see the current angle, or set an absolute angle with `rotate 0`, `90`, `180`, or `270`. Over SSH, run the same command on Atlas, for example `ssh -T atlas '/Volumes/EXT/GitHub/agent-eyes/agent-eyes rotate left'`.

The setting applies to all cameras for that Mac account and takes effect on the next optical frame, including in an open session. It is saved in `~/Library/Application Support/Agent Eyes/rotation`. Captures prefer 1920×1080 and allow half a second for exposure to settle. The initial angle is 270° clockwise for the Atlas mount. To try a single capture at native orientation, use `./agent-eyes --rotate 0 frame -o preview.jpg`.

## Serial and session interface

The serial defaults are 115200 baud, 8N1, LF termination and a 0.5-second receive window. Use `--baud`, `--eol lf|crlf|cr|none` and `--read-time SECONDS` before the subcommand to override them. Each write sends one UTF-8 command followed by the selected terminator. The harness discards already-queued input immediately before sending. Incoming bytes during the receive window may include asynchronous firmware logs.

| Command | Result |
| --- | --- |
| `devices` | JSON inventory. |
| `frame [-o PATH]` | One fresh optical JPEG. Works with the board disconnected. |
| `read` | JSON containing serial bytes received without sending anything. |
| `send COMMAND` | JSON containing write status and the serial receive window. |
| `step COMMAND [-o PATH]` | Sends once, reads, waits for settling, then opens the camera. JPEG to stdout or PATH, serial JSON to stderr. |
| `session` | Holds the serial port open until stdin closes. One JSON result per input line. |

For an interactive agent, launch `./agent-eyes session` locally, or over SSH as below. Write one request, flush stdin, and read one response line before choosing the next action. The heredoc shows a reproducible two-request exchange.

```sh
ssh -T atlas '/Volumes/EXT/GitHub/agent-eyes/agent-eyes session' > results.jsonl <<'JSONL'
{"id":1,"op":"frame"}
{"id":2,"op":"step","command":"CMD:SCREENSHOT","read_time":1,"settle":0.5}
JSONL
```

Session operations are `frame`, `read`, `send` and `step`. Responses echo the optional `id` and include `ok`. Each optical result contains `frame.mime` and `frame.base64`. Decode the latter into a JPEG or supply the base64 image directly to a vision API. Serial results contain `serial.bytes` and either `serial.text` (UTF-8) or `serial.base64` (other bytes).

```python
import base64
import json
from pathlib import Path

with open("results.jsonl") as results:
    for line in results:
        result = json.loads(line)
        if not result["ok"]:
            raise RuntimeError(result["error"])
        Path(f"frame-{result['id']}.jpg").write_bytes(base64.b64decode(result["frame"]["base64"]))
```

A successful write sets `sent` to true. Use a firmware acknowledgment or inspect the frame to establish that the command took effect. An error after a completed write retains `sent: true` and any collected reply. A write error can indicate partial transmission. Inspect the device before repeating a state-changing command. The harness holds the serial lock through each step and for the lifetime of a session. Close other serial monitors that might consume replies.

Run `python3 -m unittest discover -s tests` to exercise the serial and agent interfaces with a pseudo-terminal.
