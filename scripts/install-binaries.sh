#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
bin="$PWD/target/release"
app="$bin/freefall"
data=${XDG_DATA_HOME:-"$HOME/.local/share"}
dest="$data/freefall-x11"
entry="$data/applications/freefall-x11.desktop"
if [[ ( -e "$dest" && ! -f "$dest/.freefall-x11-build" ) || ( -e "$entry" && ! -f "$dest/.freefall-x11-build" ) ]]; then
    echo "An existing installation uses $dest or $entry. The new binary remains at $app." >&2
    exit 1
fi
mkdir -p "$dest/bin" "$data/applications"
touch "$dest/.freefall-x11-build"
for binary in freefall freefall-rtc freefall-wayland; do
    install -m 755 "$bin/$binary" "$dest/bin/$binary.new"
    mv -f -- "$dest/bin/$binary.new" "$dest/bin/$binary"
done
install -m 644 packaging/freefall.svg "$dest/freefall.svg"
install -m 644 LICENSE "$dest/LICENSE"
cat >"$dest/freefall-x11.desktop" <<DESKTOP
[Desktop Entry]
Type=Application
Name=Freefall X11
Comment=Freefall with click-through desktop ink on X11
Exec="$dest/bin/freefall" --mode linux --bar
Icon=$dest/freefall.svg
Terminal=false
Categories=Utility;
Keywords=skydive;webrtc;overlay;screen;assistant;
StartupWMClass=freefall-bar
DESKTOP
if command -v desktop-file-validate >/dev/null; then desktop-file-validate "$dest/freefall-x11.desktop"; fi
install -m 644 "$dest/freefall-x11.desktop" "$entry"
printf 'Installed Freefall X11. The original Freefall launcher is unchanged.\n'
