#!/bin/sh
# Builds and runs the Seatbelt enforce spike in a scratch directory outside the repository, then runs the App Sandbox probe.
# Usage: run.sh [scratch-dir] [python3.11 path]. Exits non-zero when any observed outcome differs from the expected one.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
scratch=${1:-"$HOME/Library/Caches/astral-106-phase-0/seatbelt"}
python=${2:-"$HOME/.local/bin/python3.11"}
python=$(PYTHONNOUSERSITE=1 "$python" -c 'import sys; print(sys.executable)')
mkdir -p "$scratch"
swift build --package-path "$here" --scratch-path "$scratch/build" >/dev/null
"$scratch/build/debug/seatbelt-spike" "$scratch/run" "$python" "$here/Tools"
