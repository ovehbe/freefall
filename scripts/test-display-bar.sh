#!/usr/bin/env bash
# Exercise the native controls only on an isolated Xvfb desktop.
set -euo pipefail
app=$(realpath "${1:-target/release/freefall}")
temp=$(mktemp -d)
trap 'rm -rf -- "$temp"' EXIT
env -i PATH=/usr/bin:/bin HOME="$temp" XDG_CONFIG_HOME="$temp/config" XDG_RUNTIME_DIR="$temp" \
    XDG_SESSION_TYPE=x11 XDG_CURRENT_DESKTOP=test WINIT_X11_SCALE_FACTOR=1 \
    xvfb-run -a -s '-screen 0 1280x720x24 -nolisten tcp' /usr/bin/python3 -I - "$app" <<'PY'
import os, subprocess, sys, time
from pathlib import Path
from Xlib import X, XK, display
from Xlib.ext import shape, xtest

assert os.environ['DISPLAY'].startswith(':') and 'xvfb-run.' in os.environ['XAUTHORITY']
d = display.Display()
root = d.screen().root
assert (d.screen().width_in_pixels, d.screen().height_in_pixels) == (1280, 720)
args = [sys.argv[1], '--mode', 'linux']
config = Path(os.environ['XDG_CONFIG_HOME']) / 'freefall'
config.mkdir(parents=True)
(config / 'session.json').write_text('invalid for listing and demo')
(config / 'display').write_text('unplugged\n')
assert subprocess.check_output(args + ['--list-displays'], text=True).strip() == 'screen\t1280x720\t+0+0\tprimary'
assert subprocess.run(args + ['--display', 'missing', '--demo'], capture_output=True).returncode != 0
assert subprocess.run(args + ['--display', 'all', '--demo'], check=True).returncode == 0
(config / 'session.json').write_text('{}')

def window(name):
    return next((w for w in root.query_tree().children
                 if w.get_wm_name() == name and w.get_attributes().map_state == X.IsViewable), None)

def wait_for(predicate, message):
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise RuntimeError('Test bar exited unexpectedly')
        value = predicate()
        if value:
            return value
        time.sleep(.05)
    raise RuntimeError(message)

def click(x, y):
    xtest.fake_input(d, X.MotionNotify, x=x, y=y)
    d.sync()
    time.sleep(.1)
    for event in (X.ButtonPress, X.ButtonRelease):
        xtest.fake_input(d, event, detail=1)
        d.sync()
        time.sleep(.07)

ink = lambda: window('Freefall X11 overlay')
proc = subprocess.Popen(args + ['--bar', '--display', 'all', '--no-wake-word', '--offline-preview'])
try:
    bar = wait_for(lambda: window('freefall'), 'Missing native control bar')
    wait_for(lambda: bar.get_geometry().height >= 190, 'Display controls missing')
    bar.set_input_focus(X.RevertToPointerRoot, X.CurrentTime)
    d.sync()
    time.sleep(.5)
    click(380,58)  # Save default; the explicit target overrides the missing output.
    wait_for(lambda: (config / 'display').read_text().strip() == 'all', 'Preference was not saved')
    click(465,130)
    overlay = wait_for(ink, 'Test overlay did not display ink')
    assert not overlay.shape_get_rectangles(shape.SK.Input).rectangles
    click(560,130)
    wait_for(lambda: not ink(), 'Clear overlay failed')
    click(465,130)
    wait_for(ink, 'Second preview failed')
    click(315,58)
    click(110,85)  # Primary in the selector
    wait_for(lambda: not ink(), 'Changing displays did not remove the previous preview')
    assert (config / 'display').read_text().strip() == 'all', 'Implicit preference change'
    click(380,58)
    wait_for(lambda: (config / 'display').read_text().strip() == 'primary', 'Wrong display selected')
    click(465,130)
    wait_for(ink, 'Primary preview failed')
    for _ in range(2):
        for event in (X.KeyPress, X.KeyRelease):
            xtest.fake_input(d, event, detail=d.keysym_to_keycode(XK.XK_Escape))
            d.sync()
            time.sleep(.06)
    wait_for(lambda: not ink(), 'Double Escape did not clear preview')
    click(593,26)
    assert proc.wait(timeout=8) == 0
    assert (config / 'session.json').read_text() == '{}'
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait()
    d.close()
print('Private X11 bar passed. Selection, preview, clear, double Escape, explicit default and shutdown.')
PY
