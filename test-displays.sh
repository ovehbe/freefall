#!/usr/bin/env bash
# One build, mandatory offline checks, human verification, then local packaging.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
umask 077
root=$(pwd -P)
# Manual audio testing is separate from the credential-free packaging checks.
# Keep the real user profile, but never start listening or sharing on launch.
case ${1:-} in
    --live-controls)
        [[ -x target/release/freefall ]] || { echo 'Build first with bash test-displays.sh.' >&2; exit 1; }
        (cd target/release && sha256sum --check --strict SHA256SUMS)
        echo 'Normal controls. Wake starts listening. Connect or a wake phrase can share all displays.'
        exec "$root/target/release/freefall" --mode linux --bar --display all --no-wake-word --bar-theme dark
        ;;
    "") ;;
    *) echo 'Usage: bash test-displays.sh [--live-controls]' >&2; exit 2 ;;
esac
mkdir -p .deps
work=$(mktemp -d "$root/.deps/displays.XXXXXXXX")
step=prerequisites
finish() {
    local result=$?
    rm -rf -- "$work"
    if ((result != 0)); then
        printf '\nFAIL · %s. No new package created. Installed copies unchanged.\n' "$step" >&2
    fi
}
trap finish EXIT
trap 'exit 130' INT TERM HUP
fail() { printf '%s\n' "$*" >&2; exit 1; }
for tool in Xvfb xvfb-run xauth dpkg-deb desktop-file-validate sha256sum ldd; do
    command -v "$tool" >/dev/null || fail "Required check unavailable. Install $tool (see X11.md)."
done
[[ $(dpkg --print-architecture) == amd64 && $(uname -m) == x86_64 ]] || fail 'Use an amd64 Ubuntu build host.'
/usr/bin/python3 -I -c 'import Xlib' || fail 'Install python3-xlib for private X11 tests.'
if ! command -v nfpm >/dev/null; then
    /usr/bin/python3 -I -c 'import yaml' || fail 'Install python3-yaml for dpkg-deb packaging.'
fi

step='release build, formatting, offline tests and Clippy'
unset FREEFALL_PRIVATE_X11 FREEFALL_ACCESS_TOKEN FREEFALL_ACCOUNT_ID OPENAI_API_KEY
export CODEX_HOME="$work/codex" XDG_CONFIG_HOME="$work/config" XDG_STATE_HOME="$work/state"
export XDG_CACHE_HOME="$work/cache" XDG_DATA_HOME="$work/data"
export FREEFALL_DISPLAY_TESTS=1
printf 'Building Freefall 0.2.0 and both helpers. The first build can take several minutes.\n'
if ! bash build-x11.sh --build-only > "$work/build.log" 2>&1; then
    tail -60 "$work/build.log" >&2
    fail 'See .deps/build-x11.log and .deps/test-x11.log for details.'
fi
grep -E 'ignored,|X11 demo passed\.' "$work/build.log" || true
grep -q '^X11 demo passed\.' .deps/test-x11.log || fail 'Required X11 demo was skipped or failed.'
for test in private_x11_capture_input_and_layout_change wide_desktop_jpeg_encodes_and_decodes_on_one_track \
    replies_survive_missing_points_and_gaps_and_callouts_stay_on_one_screen \
    captions_follow_one_selected_output_and_fit_including_dragged_corners \
    selected_regions_only_and_jpeg_preserves_arrangement_and_black_gaps; do
    grep -Eq "^test .*${test} \.\.\. ok$" .deps/build-x11.log || fail "Required test missing: $test"
done
binaries=(freefall freefall-rtc freefall-wayland)
release="$root/target/release"
app="$release/freefall"
cp "$release/SHA256SUMS" "$work/SHA256SUMS"
check_build() {
    cmp "$work/SHA256SUMS" "$release/SHA256SUMS"
    (cd "$release" && sha256sum "${binaries[@]}") | cmp - "$work/SHA256SUMS"
    (cd "$release" && sha256sum --check --strict SHA256SUMS)
}
step='release checksums and private native bar'
check_build
bash scripts/test-display-bar.sh "$app" > "$work/bar.log" 2>&1 || { cat "$work/bar.log" >&2; fail "Private bar test failed."; }
grep -F "Private X11 bar passed." "$work/bar.log"
printf '\nPASS · build, format, Clippy, offline suite, three hashes, Xvfb overlay, input and bar\n'

step='desktop verification'
[[ -t 0 && -n ${DISPLAY:-} && -z ${WAYLAND_DISPLAY:-} && ${XDG_SESSION_TYPE:-x11} == x11 ]] ||
    fail 'Visual checks pending. Run bash test-displays.sh in a terminal on the native X11 desktop.'
# Keep the original Xauthority cookie when isolating the account and preferences.
export XAUTHORITY="${XAUTHORITY:-$HOME/.Xauthority}"
export HOME="$work/home"
mkdir -p "$HOME"
"$app" --mode linux --list-displays | tee "$work/outputs"
other=$(awk -F '\t' '$4 == "-" {print $1; exit}' "$work/outputs")
[[ -n $other ]] || fail 'A second active connector is required for the non-primary visual test.'
for display in primary "$other" all; do
    printf '\nOffline demo on %s\n' "$display"
    "$app" --mode linux --demo --display "$display" --no-wake-word
done
printf '\nChoose a display and Test overlay. Drag the Freefall logo and try the Replies menu.\n'
printf 'Click through the ink and the reply text, then use Clear overlay.\n'
printf 'Repeat on All displays. Close the bar to return to this terminal.\n'
printf 'Mic, Wake and Connect are disabled in this preview. For a separate manual test, use bash test-displays.sh --live-controls.\n'
"$app" --mode linux --bar --display all --no-wake-word --offline-preview
"$app" --mode linux --list-displays | cmp - "$work/outputs" || fail 'The display list changed. Repeat the test.'
read -r -p 'Displays, reply bubble, click-through and clearing all worked? [y/N] ' answer
case "$answer" in
    y|Y|yes|Yes|YES) ;;
    *) fail 'Visual checks not approved.' ;;
esac
printf 'PASS · desktop checks confirmed\n'
step='post-test checksums'
check_build
step='Debian packaging and extracted executable checks'
# shellcheck source=scripts/package-displays.sh
source scripts/package-displays.sh
package_displays
printf 'PASS · tested binaries verified in the local Debian package. No installation performed.\n'
