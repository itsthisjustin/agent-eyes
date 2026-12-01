# Using the Agent Eyes hardware bench

When the user asks you to inspect or test the hardware, use the IPEVO document camera and ESP32 on Atlas. A request such as the one below is enough to start.

> Test the reader on Atlas. Capture the physical screen, tell me which book and reading progress it shows, then request a framebuffer over serial. Take a second photo and check whether the visible screen changed.

## Observe the screen

Run the harness on the Mac connected to the devices. On Atlas, use the repository root. Keep images together in a fresh directory for each run.

```sh
run_dir=$(mktemp -d)
./agent-eyes devices
./agent-eyes frame -o "$run_dir/before.jpg"
```

From another machine, run these commands instead. Use the SSH alias configured for Atlas. Redirection saves the photo on the machine where your image viewer runs.

```sh
run_dir=$(mktemp -d)
ssh -T atlas '/Volumes/EXT/GitHub/agent-eyes/agent-eyes devices'
ssh -T atlas '/Volumes/EXT/GitHub/agent-eyes/agent-eyes frame' > "$run_dir/before.jpg"
```

If `devices` reports an empty `ports` list, check that the ESP32 is powered and connected over USB. Camera-only captures still work. Check the exit status and open the JPEG with your image viewer. If the image is sideways, turn it in the direction the **image** needs to move. For example, if the top of the screen points left, run `./agent-eyes rotate right` on Atlas. Use `rotate left` for the opposite direction. Capture another frame and inspect it. The setting persists for this Mac account, including SSH sessions. Run `./agent-eyes rotate` to read the current angle, or `./agent-eyes --rotate 0 frame -o preview.jpg` to preview the camera's native orientation.

## Send an action and inspect the result

Choose a command implemented by the device's installed firmware. The connected reader accepts `CMD:SCREENSHOT` as a read-only smoke test. The example below collects its serial reply and captures a fresh optical frame.

```sh
./agent-eyes --read-time 1 step 'CMD:SCREENSHOT' -o "$run_dir/after.jpg" 2>"$run_dir/serial.json"
```

Over SSH, use the same run directory on the client.

```sh
ssh -T atlas "/Volumes/EXT/GitHub/agent-eyes/agent-eyes --read-time 1 step 'CMD:SCREENSHOT'" > "$run_dir/after.jpg" 2>"$run_dir/serial.json"
```

For a screen-changing test, substitute the firmware's documented command for the requested action. Give slow displays time to refresh with `--settle 2` before `step`. Open the new JPEG, compare it with the expected visible result, and report what you saw with the frame path. If a step fails after sending, capture a fresh frame before deciding whether to repeat the command.

For a sequence of actions, use `./agent-eyes session` to keep the port open. Send one JSON object per line, inspect each reply, and choose the next action from the feedback. For example, `{"id":1,"op":"frame"}` returns a JPEG in `frame.base64`. Use session stdin for dynamically generated command text. See the [README](README.md) for the JSON protocol, device selection, and camera permission setup.
