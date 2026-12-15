#!/usr/bin/env bash
# Keep only compilation and offline test output in the log.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
case ${1:-} in
    --check) exec bash scripts/build-x11.sh --check ;;
    --build-only|--no-launch|"") ;;
    *) printf '%s\n' 'Usage: build-x11.sh [--check | --build-only | --no-launch]' >&2; exit 2 ;;
esac
mkdir -p .deps
(umask 077; bash scripts/build-x11.sh 2>&1 | tee .deps/build-x11.log)
if [[ ${1:-} == --build-only ]]; then exec bash install-x11.sh --test-only; fi
exec bash install-x11.sh "$@"
