#!/usr/bin/env bash
# Sourced only after test-displays.sh receives visual approval and rechecks hashes.
# Both packagers read the release manifest and consume the same clean staging tree.
stage_dpkg_tree() {
    /usr/bin/python3 -I - <<'PY'
import os
import shutil
from pathlib import Path
import yaml

spec = yaml.safe_load(Path("packaging/nfpm.yaml").read_text())
deb = spec["overrides"]["deb"]
tree = Path("debian")
for item in spec["contents"]:
    dst = tree / item["dst"].lstrip("/")
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(item["src"], dst)
    dst.chmod(item["file_info"]["mode"])
fields = {
    "Package": spec["name"],
    "Version": os.environ["VERSION"] + "-" + spec["release"],
    "Architecture": spec["arch"],
    "Section": spec["section"],
    "Priority": spec["priority"],
    "Maintainer": spec["maintainer"],
    "Homepage": spec["homepage"],
    "Depends": ", ".join(deb["depends"]),
    "Recommends": ", ".join(deb["recommends"]),
    "Description": spec["description"].strip().replace("\n", "\n "),
}
control = tree / "DEBIAN" / "control"
control.parent.mkdir()
control.write_text("".join(f"{key}: {value}\n" for key, value in fields.items()))
PY
}

package_displays() {
    local name=freefall-x11-multidisplay_0.2.0-1_amd64.deb
    local candidate="$work/$name" extracted="$work/extracted" bin depends installed
    export VERSION=0.2.0
    (
        umask 022
        mkdir -p "$work/stage/dist/bin"
        cd "$work/stage"
        for bin in "${binaries[@]}"; do
            install -m 0755 "$release/$bin" "dist/bin/$bin"
        done
        (cd dist/bin && sha256sum --check --strict "$work/SHA256SUMS")
        cp -- "$root/README.md" "$root/LICENSE" .
        mkdir packaging
        cp -- "$root"/packaging/{nfpm.yaml,freefall.desktop,freefall.svg} packaging/
        if command -v nfpm >/dev/null; then
            nfpm package --config packaging/nfpm.yaml --packager deb --target "$candidate"
        else
            echo 'nFPM unavailable. Using dpkg-deb with packaging/nfpm.yaml.'
            stage_dpkg_tree
            dpkg-deb --build --root-owner-group debian "$candidate"
        fi
    )
    [[ $(dpkg-deb -f "$candidate" Package) == freefall ]]
    [[ $(dpkg-deb -f "$candidate" Version) == 0.2.0-1 ]]
    [[ $(dpkg-deb -f "$candidate" Architecture) == amd64 ]]
    depends=$(dpkg-deb -f "$candidate" Depends)
    for lib in libpipewire-0.3-0 libopus0 libxkbcommon0 libgbm1 libxcb1 libstdc++6; do
        [[ $depends == *"$lib"* ]] || fail "Package dependency missing: $lib"
    done
    dpkg-deb -c "$candidate" | tee "$work/contents"
    dpkg-deb -x "$candidate" "$extracted"
    (cd "$extracted/usr/bin" && sha256sum --check --strict "$work/SHA256SUMS")
    for bin in "${binaries[@]}"; do
        grep -Fq "./usr/bin/$bin" "$work/contents"
        [[ $(stat -c %a "$extracted/usr/bin/$bin") == 755 ]]
        ldd "$extracted/usr/bin/$bin" > "$work/$bin.ldd"
        if grep -q 'not found' "$work/$bin.ldd"; then
            cat "$work/$bin.ldd" >&2
            fail "Missing runtime libraries for $bin"
        fi
    done
    local launcher="$extracted/usr/share/applications/freefall.desktop"
    desktop-file-validate "$launcher"
    grep -Fxq 'Exec=freefall --mode linux --bar' "$launcher"
    cmp packaging/freefall.svg "$extracted/usr/share/icons/hicolor/scalable/apps/freefall.svg"
    cmp LICENSE "$extracted/usr/share/licenses/freefall/LICENSE"
    cmp README.md "$extracted/usr/share/doc/freefall/README.md"
    [[ $("$extracted/usr/bin/freefall" --version) == 'freefall 0.2.0' ]]
    "$extracted/usr/bin/freefall" --help > "$work/help"
    grep -q -- '--list-displays' "$work/help"
    bash scripts/test-x11.sh "$extracted/usr/bin/freefall" | tee "$work/extracted.log"
    grep -q '^X11 demo passed\.' "$work/extracted.log"
    (cd "$work" && sha256sum "$name" > "$name.sha256")
    mkdir -p dist
    chmod 0644 "$candidate" "$candidate.sha256"
    mv -f -- "$candidate.sha256" "dist/$name.sha256"
    mv -f -- "$candidate" "dist/$name"
    printf '\nPackage: %s/dist/%s\n' "$root" "$name"
    cat "dist/$name.sha256"
    installed=$(dpkg-query -W -f='${db:Status-Status} ${Version}' freefall 2>/dev/null || true)
    if [[ $installed == 'installed 0.2.0-1' ]]; then
        printf 'Optional install: sudo apt install --reinstall ./dist/%s\n' "$name"
    else
        printf 'Optional install: sudo apt install ./dist/%s\n' "$name"
    fi
    echo 'After installation, check /usr/bin/freefall --mode linux --list-displays'
}
