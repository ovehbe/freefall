#!/usr/bin/env bash
# Exercise the native controls only on an isolated Xvfb desktop.
set -euo pipefail
app=$(realpath "${1:-target/release/freefall}")
temp=$(mktemp -d)
trap 'rm -rf -- "$temp"' EXIT
env -i PATH=/usr/bin:/bin HOME="$temp" XDG_CONFIG_HOME="$temp/config" XDG_RUNTIME_DIR="$temp" \
    XDG_SESSION_TYPE=x11 XDG_CURRENT_DESKTOP=test WINIT_X11_SCALE_FACTOR=1 \
    PULSE_SERVER="unix:$temp/no-pulse" FREEFALL_WAKE_MODEL_DIR="$temp/no-model" \
    xvfb-run -a -s '-screen 0 1280x720x24 -nolisten tcp' /usr/bin/python3 -I - "$app" <<'PY'
import json, os, subprocess, sys, time
from pathlib import Path
from Xlib import X, XK, Xatom, display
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

def wait_for(predicate, message, seconds=6):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise RuntimeError('Test bar exited unexpectedly')
        value = predicate()
        if value:
            return value
        time.sleep(.05)
    raise RuntimeError(message)

def click(x, y, button=1):
    xtest.fake_input(d, X.MotionNotify, x=x, y=y)
    d.sync()
    time.sleep(.1)
    for event in (X.ButtonPress, X.ButtonRelease):
        xtest.fake_input(d, event, detail=button)
        d.sync()
        time.sleep(.07)

# Advertise EWMH support and inspect requests without needing a window manager.
above = d.intern_atom('_NET_WM_STATE_ABOVE')
state = d.intern_atom('_NET_WM_STATE')
root.change_property(d.intern_atom('_NET_SUPPORTED'), Xatom.ATOM, 32, [state, above])
root.change_attributes(event_mask=X.SubstructureNotifyMask)
d.sync()

def level_request(action):
    while d.pending_events():
        ev = d.next_event()
        if ev.type == X.ClientMessage and ev.client_type == state and ev.window.id == bar.id:
            if tuple(ev.data[1][:2]) == (action, above):
                return True
    return False

def assert_unpinned():
    prop = bar.get_full_property(state, Xatom.ATOM)
    assert not prop or above not in prop.value, 'Bar opened pinned'
    assert not level_request(1), 'Bar requested Keep on top at startup'

def toggle_pin():
    click(255,25,3)
    click(279,42)
    click(255,25)  # Dismiss the menu if still open.

def reply_width():
    card = window('Freefall reply')
    if not card:
        return 0
    return max((r.width for r in card.shape_get_rectangles(shape.SK.Bounding).rectangles), default=0)

ink = lambda: window('Freefall X11 overlay')
handle = lambda: window('Freefall reply handle')
controls = config / 'bar.json'
original = {'mic': True, 'wake': True, 'overlay': False}
controls.write_text(json.dumps(original))
proc = subprocess.Popen(args + ['--bar', '--display', 'all', '--no-wake-word', '--offline-preview'])
try:
    bar = wait_for(lambda: window('freefall'), 'Missing native control bar')
    wait_for(lambda: bar.get_geometry().height >= 190, 'Display controls missing')
    bar.set_input_focus(X.RevertToPointerRoot, X.CurrentTime)
    d.sync()
    time.sleep(.5)
    assert_unpinned()
    click(380,58)  # Save default; the explicit target overrides the missing output.
    wait_for(lambda: (config / 'display').read_text().strip() == 'all', 'Preference was not saved')
    click(465,130)
    overlay = wait_for(ink, 'Test overlay did not display ink')
    assert not overlay.shape_get_rectangles(shape.SK.Input).rectangles
    card = wait_for(lambda: window('Freefall reply'), 'Missing reply')
    assert not card.shape_get_rectangles(shape.SK.Input).rectangles
    logo = wait_for(handle, 'Missing draggable logo')
    geo = logo.get_geometry()
    cx, cy = geo.x + 21, geo.y + 21
    assert abs(cx - 640) <= 1 and 400 < cy < 640
    click(cx,cy+70)
    assert root.query_pointer().child == X.NONE, 'Reply intercepted input'
    assert d.get_input_focus().focus.id == bar.id
    wait_for(lambda: reply_width() > 100, 'Missing caption text')
    click(cx,cy)
    wait_for(lambda: 0 < reply_width() <= 42, 'Click did not fold')
    xtest.fake_input(d, X.MotionNotify, x=900, y=400)
    d.sync()
    time.sleep(.1)
    xtest.fake_input(d, X.MotionNotify, x=cx, y=cy)
    d.sync()
    wait_for(lambda: reply_width() > 100, 'Hover did not reveal')
    xtest.fake_input(d, X.ButtonPress, detail=1)
    xtest.fake_input(d, X.MotionNotify, x=984, y=310)
    xtest.fake_input(d, X.ButtonRelease, detail=1)
    d.sync()
    wait_for(lambda: abs(logo.get_geometry().x + 21 - 984) <= 2, 'Logo did not move')
    prefs = config / 'replies.json'
    wait_for(prefs.exists, 'Reply position was not remembered')
    assert json.loads(prefs.read_text())['output'] == 'screen'
    assert d.get_input_focus().focus.id == bar.id
    click(435,26)
    wait_for(lambda: bar.get_geometry().height > 270, 'Missing Replies controls')
    click(36,171)
    wait_for(lambda: not handle() and not window('Freefall reply'), 'Could not hide replies')
    assert ink() and not json.loads(prefs.read_text())['visible']
    click(36,171)
    wait_for(handle, 'Could not restore reply')
    click(435,26)
    wait_for(lambda: bar.get_geometry().height < 220, 'Replies drawer did not close')
    toggle_pin()
    wait_for(lambda: level_request(1), 'Keep on top menu did not send EWMH add')
    toggle_pin()
    wait_for(lambda: level_request(0), 'Keep on top menu did not send EWMH remove')
    click(560,130)
    wait_for(lambda: not ink() and not handle() and not window('Freefall reply'), 'Clear overlay failed')
    click(465,130)
    wait_for(ink, 'Second preview failed')
    wait_for(handle, 'Missing second reply')
    assert abs(handle().get_geometry().x + 21 - 984) <= 2
    wait_for(lambda: 0 < reply_width() <= 42, 'Reply did not auto-hide', seconds=11)
    click(315,58)
    click(110,85)  # Primary in the selector
    wait_for(lambda: not ink() and not handle(), 'Changing displays did not remove the previous preview')
    assert (config / 'display').read_text().strip() == 'all', 'Implicit preference change'
    click(380,58)
    wait_for(lambda: (config / 'display').read_text().strip() == 'primary', 'Wrong display selected')
    click(465,130)
    wait_for(ink, 'Primary preview failed')
    wait_for(lambda: reply_width() > 100, 'New reply did not auto-reveal')
    for _ in range(2):
        for event in (X.KeyPress, X.KeyRelease):
            xtest.fake_input(d, event, detail=d.keysym_to_keycode(XK.XK_Escape))
            d.sync()
            time.sleep(.06)
    wait_for(lambda: not ink() and not handle(), 'Double Escape did not clear preview')
    click(593,26)
    assert proc.wait(timeout=8) == 0
    assert (config / 'session.json').read_text() == '{}'
    assert json.loads(controls.read_text()) == original, 'Preview changed live defaults'
    controls.unlink()

    # A normal bar in the same isolated home exercises real clipboard transfer.
    # Only the local fixture may handle login. No Connect, audio or live account.
    import shlex
    assert not (config / 'accounts.json').exists()
    local = Path(os.environ['HOME'])
    fixture = local / 'codex'
    fixture.write_text("""#!/bin/sh
set -eu
test "$PWD" = "$CODEX_HOME"
test "$3" = login
umask 077
echo '{"tokens":{"access_token":"test-token","account_id":"test-id"}}' > auth.json
""")
    fixture.chmod(0o700)
    def open_bar():
        global proc, bar
        proc = subprocess.Popen(args + ['--bar', '--no-wake-word', '--bar-theme', 'dark'])
        bar = wait_for(lambda: window('freefall'), 'Missing profile bar')
        bar.set_input_focus(X.RevertToPointerRoot, X.CurrentTime)
        d.sync()
        time.sleep(.5)
        assert_unpinned()

    def chip_colors():
        return [bar.get_image(x,125,1,1,X.ZPixmap,0xffffffff).data[:3] for x in (35, 165)]

    open_bar()
    initial = chip_colors()
    click(39,130)  # Mic for the next connection
    click(180,130)  # Overlay off
    toggle_pin()
    wait_for(lambda: level_request(1), 'Could not pin the live bar')
    assert not controls.exists(), 'Controls were saved without Save default'
    click(380,58)
    wait_for(controls.exists, 'Missing saved controls')
    assert json.loads(controls.read_text()) == {'mic': True, 'wake': False, 'overlay': False}
    saved = chip_colors()
    assert all(a != b for a,b in zip(initial, saved)), 'Chips did not change'
    click(39,130)
    click(180,130)
    click(593,26)
    assert proc.wait(timeout=8) == 0
    open_bar()
    assert chip_colors() == saved, 'Mic and Overlay did not survive a restart'
    click(465,130)
    assert not ink(), 'Overlay was not disabled'
    click(39,130)
    click(180,130)
    click(380,58)
    wait_for(lambda: json.loads(controls.read_text()) == {'mic': False, 'wake': False, 'overlay': True},
             'Could not overwrite the defaults')
    assert (config / 'session.json').read_text() == '{}'
    print('Private X11 defaults passed. Save, restart, overwrite, preview isolation and pin reset.')

    def connect_color():
        return bar.get_image(495,18,1,1,X.ZPixmap,0xffffffff).data[:3]

    enabled = connect_color()
    click(360,26)  # Accounts
    wait_for(lambda: bar.get_geometry().height >= 300, 'Missing Accounts')
    click(235,246)  # Profile CLI
    click(147,195)  # System PATH (the fixture below)
    settings = config / 'accounts.json'
    wait_for(settings.exists, 'CLI choice was not saved')
    click(537,173)  # Add account
    time.sleep(.2)
    for sym in [XK.XK_w, XK.XK_o, XK.XK_r, XK.XK_k, XK.XK_Return]:
        for ev in (X.KeyPress, X.KeyRelease):
            xtest.fake_input(d,ev,detail=d.keysym_to_keycode(sym))
            d.sync()
            time.sleep(.04)
    wait_for(lambda: connect_color() != enabled, 'Unsigned profile could connect')
    prefs = json.loads(settings.read_text())
    assert prefs['cli'] == 'System'
    assert prefs['profiles'] == [{'id':prefs['selected'], 'name':'work'}]
    click(510,234)  # Copy command
    selection = d.intern_atom('CLIPBOARD')
    text = d.intern_atom('UTF8_STRING')
    prop = d.intern_atom('FREEFALL_TEST_COMMAND')
    wait_for(lambda: d.get_selection_owner(selection), 'Copy did not reach X11')
    root.convert_selection(selection, text, prop, X.CurrentTime)
    d.sync()
    command = wait_for(lambda: root.get_full_property(prop, text), 'No clipboard text').value.decode()
    assert shlex.split(command) == [args[0], '--login', '--account', prefs['selected']]
    subprocess.run(shlex.split(command), env={**os.environ, 'PATH':str(local)}, check=True, timeout=5)
    wait_for(lambda: connect_color() == enabled, 'The bar missed the completed login')
    assert not (local / '.codex').exists()
    assert 'test-token' not in settings.read_text()
    click(593,26)
    assert proc.wait(timeout=8) == 0
    print('Private account sign-in passed. Profile creation, clipboard, isolated CLI and automatic detection.')
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait()
    d.close()
print('Private X11 bar passed. Selection, click-through, draggable replies, focus, Keep on top, clear, double Escape and shutdown.')
PY
