#!/bin/sh
# Builds and runs the Seatbelt enforce Swift driver in a scratch directory outside the repository, taking [scratch-dir] [python3.11 path].
# It exits non-zero on any unexpected outcome, and the App Sandbox probe is the separate AppSandbox/build_and_run.sh.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
scratch=${1:-"$HOME/Library/Caches/astral-106-phase-0/seatbelt"}
python=${2:-"$HOME/.local/bin/python3.11"}
python=$(PYTHONNOUSERSITE=1 "$python" -c 'import sys; print(sys.executable)')
mkdir -p "$scratch"
swift build --package-path "$here" --scratch-path "$scratch/build" >/dev/null
"$scratch/build/debug/seatbelt-spike" "$scratch/run" "$python" "$here/Tools"
