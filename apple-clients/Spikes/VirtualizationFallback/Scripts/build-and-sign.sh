#!/bin/sh
# Builds the vzspike tool into the given scratch directory and ad-hoc signs it with the virtualization entitlement.
# Run from anywhere: build-and-sign.sh SCRATCH_DIR, which prints the signed binary path.
set -eu
scratch=${1:?scratch directory}
here=$(cd "$(dirname "$0")/.." && pwd)
swift build -c release --package-path "$here" --scratch-path "$scratch/swiftpm" >&2
binary=$scratch/swiftpm/release/vzspike
codesign --force --sign - --entitlements "$here/Resources/vzspike.entitlements" "$binary" >&2
codesign -d --entitlements - "$binary" 2>&1 | grep -c com.apple.security.virtualization >&2
echo "$binary"
