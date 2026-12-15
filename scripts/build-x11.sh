#!/usr/bin/env bash
# Build a side-by-side copy for elementary OS 8 / Ubuntu 24.04, without changing system packages.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
root=$(pwd -P)
export PATH="$HOME/.cargo/bin:$PATH"
stage="$root/.deps/x11-build"
export CARGO_TARGET_DIR="$root/target"
fail() { printf '%s\n' "$*" >&2; exit 1; }
for cmd in cargo rustc gcc g++ pkg-config patch curl tar sha256sum python3; do
    command -v "$cmd" >/dev/null || fail "Missing build tool $cmd. See X11.md."
done
multi=$(gcc -print-multiarch)
lib="$stage/usr/lib/$multi"
export PATH="$stage/usr/bin:$PATH"
export PKG_CONFIG_PATH="$lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
missing=()
command -v nasm >/dev/null || missing+=(nasm)
pkg-config --exists libspa-0.2 || missing+=(libspa-0.2-dev)
pkg-config --exists libpipewire-0.3 || missing+=(libpipewire-0.3-dev)
pkg-config --exists opus || missing+=(libopus-dev)
clang_lib=$(ldconfig -p | awk '/libclang(-[0-9]+)?\.so/ && !found {print $NF; found=1}')
if [[ -n "$clang_lib" && -z ${LIBCLANG_PATH:-} ]]; then
    export LIBCLANG_PATH="$clang_lib"
fi
printf 'Building in %s with %s\n' "$root" "$(rustc --version)"
if ((${#missing[@]})); then
    printf 'Private build dependencies: %s\n' "${missing[*]}"
fi
if [[ ${1:-} == --check ]]; then
    command -v xvfb-run >/dev/null && /usr/bin/python3 -I -c 'import Xlib; print("Private display test tools are available.")'
    exit 0
fi
if ((${#missing[@]})); then
    # apt verifies against the signed repository index. Only extract to the build tree.
    for cmd in apt-get dpkg-deb; do
        command -v "$cmd" >/dev/null || fail "Missing $cmd. See X11.md."
    done
    mkdir -p "$stage"
    packages=$(mktemp -d "$stage/packages.XXXXXXXX")
    trap 'rm -rf -- "$packages"' EXIT
    (
        cd "$packages"
        apt-get -o Acquire::Retries=2 download "${missing[@]}" ||
            fail 'Package download failed. Refresh the Ubuntu package index and retry, or see X11.md.'
        for deb in ./*.deb; do dpkg-deb -x "$deb" "$stage"; done
    )
    # Relocate headers, pkg-config metadata and linker names without touching /usr.
    python3 - "$stage" "$lib" "$multi" <<'PY'
from pathlib import Path
import sys
stage, lib, arch = sys.argv[1:]
for pc in (Path(lib)/'pkgconfig').glob('*.pc'):
    text = pc.read_text()
    lines = [line.replace('=/usr', '=' + stage + '/usr', 1)
             if line.startswith(('prefix=/usr','libdir=/usr','includedir=/usr','exec_prefix=/usr'))
             else line for line in text.splitlines()]
    pc.write_text('\n'.join(lines)+'\n')
for name in ['libpipewire-0.3', 'libopus']:
    link = Path(lib) / (name + '.so')
    runtime = Path('/usr/lib') / arch / (name + '.so.0')
    if link.is_symlink() and not link.exists() and runtime.exists():
        link.unlink()
        link.symlink_to(runtime)
PY
fi
pkg-config --print-errors --exists libpipewire-0.3 libspa-0.2 opus xkbcommon gbm xcb || fail 'Missing development files. See X11.md.'
command -v nasm >/dev/null || fail 'NASM is unavailable.'
bash scripts/prepare-deps.sh
jobs=${CARGO_BUILD_JOBS:-6}
printf 'Compiling Freefall and both helpers. The first build may take several minutes.\n'
cargo build --locked --release --jobs "$jobs" --bins
cargo test --locked --release --jobs "$jobs" --lib x11_overlay::tests
if [[ ${FREEFALL_DISPLAY_TESTS:-0} == 1 ]]; then
    # Reuse exactly the same PATH, pkg-config metadata and SCTP patch.
    cargo fmt --all --check
    (
        unset DISPLAY WAYLAND_DISPLAY SWAYSOCK HYPRLAND_INSTANCE_SIGNATURE DBUS_SESSION_BUS_ADDRESS
        unset FREEFALL_ACCESS_TOKEN FREEFALL_ACCOUNT_ID OPENAI_API_KEY
        export XDG_SESSION_TYPE=test XDG_CURRENT_DESKTOP=test
        # Several offline cases create and immediately execute temporary programs.
        # Avoid ETXTBSY from a concurrent test forking with the writer still open.
        RUST_TEST_THREADS=1 cargo test --release --jobs "$jobs" --locked --offline
    )
    cargo clippy --release --jobs "$jobs" --locked --offline --all-targets -- -D warnings
fi
(cd "$CARGO_TARGET_DIR/release" && sha256sum freefall freefall-rtc freefall-wayland > SHA256SUMS)
