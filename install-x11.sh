#!/usr/bin/env bash
# Test and install a prebuilt copy for this user. No credentials or network needed.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
case ${1:-} in
    --test-only|--no-launch|"") ;;
    *) printf '%s\n' 'Usage: install-x11.sh [--test-only | --no-launch]' >&2; exit 2 ;;
esac
if [[ ! -f target/release/SHA256SUMS ]]; then
    echo 'Build the X11 version with bash build-x11.sh before installing.' >&2
    exit 1
fi
mkdir -p .deps
(
    umask 077
    (cd target/release && sha256sum --check SHA256SUMS)
    if command -v xvfb-run >/dev/null && command -v xauth >/dev/null && /usr/bin/python3 -I -c 'import Xlib' 2>/dev/null; then
        printf 'Checking ink and click-through inside a private X11 display (about 10 seconds).\n'
        bash scripts/test-x11.sh "$PWD/target/release/freefall"
    else
        printf 'Private display test skipped. Xvfb, xauth and python3-xlib are needed.\n' >&2
    fi
    if [[ ${1:-} != --test-only ]]; then
        bash scripts/install-binaries.sh
    fi
    if [[ -z ${1:-} && -n ${DISPLAY:-} && -z ${WAYLAND_DISPLAY:-} ]]; then
        printf 'Starting the offline demo on this display.\n'
        "${XDG_DATA_HOME:-$HOME/.local/share}/freefall-x11/bin/freefall" --mode linux --demo --no-wake-word
    fi
) 2>&1 | tee .deps/test-x11.log
if [[ -z ${1:-} && -n ${DISPLAY:-} && -z ${WAYLAND_DISPLAY:-} ]]; then
    printf 'Opening Freefall X11. Use Connect only when ready to share your desktop.\n'
    exec "${XDG_DATA_HOME:-$HOME/.local/share}/freefall-x11/bin/freefall" --mode linux --bar --no-wake-word
fi
