#!/bin/sh
# Builds probe.c into an ad-hoc signed bundle once per entitlements variant and runs each variant against a bundled copy of Python.
# Entitlement files mirror the keys of AstralApp-macOS.entitlements (sandboxed) and AstralApp-DirectDownload.entitlements (hardened runtime, no sandbox).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
scratch=${1:-"$HOME/Library/Caches/astral-106-phase-0/seatbelt"}/appsandbox
python_prefix=${2:-"$HOME/.local/share/uv/python/cpython-3.11.15-macos-aarch64-none"}
rm -rf "$scratch"
mkdir -p "$scratch"
python3.11 -c 'import socket,sys,time
s=socket.socket(); s.bind(("127.0.0.1",0)); s.listen(8); print(s.getsockname()[1], flush=True); time.sleep(120)' >"$scratch/port.txt" &
fixture=$!
cleanup() {
    kill $fixture 2>/dev/null || true
    rm -rf "$HOME"/Library/Containers/com.astral.spike.*
}
rm -rf "$HOME"/Library/Containers/com.astral.spike.*
trap cleanup EXIT
while [ ! -s "$scratch/port.txt" ]; do sleep 0.1; done
port=$(cat "$scratch/port.txt")
build_variant() {
    name=$1 entitlements=$2 options=$3
    bundle="$scratch/$name.app"
    mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
    cat >"$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.astral.spike.$name</string>
<key>CFBundleName</key><string>$name</string>
<key>CFBundleExecutable</key><string>probe</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
    clang -o "$bundle/Contents/MacOS/probe" "$here/probe.c"
    ditto "$python_prefix" "$bundle/Contents/Resources/python"
    # shellcheck disable=SC2086
    codesign --force --sign - $options --entitlements "$entitlements" --deep "$bundle" 2>&1 | grep -v "replacing existing signature" || true
    echo "=== $name ($(codesign -d --entitlements - --xml "$bundle" 2>/dev/null | plutil -convert json -o - - | tr -d '\n'))"
    container="$HOME/Library/Containers/com.astral.spike.$name/Data/Library/Application Support/python"
    for where in bundled outside container; do
        case $where in
            bundled) interpreter="$bundle/Contents/Resources/python/bin/python3.11" ;;
            outside) interpreter="$python_prefix/bin/python3.11" ;;
            container)
                [ -d "$HOME/Library/Containers/com.astral.spike.$name" ] || continue
                mkdir -p "$(dirname "$container")" && ditto "$python_prefix" "$container"
                interpreter="$container/bin/python3.11" ;;
        esac
        echo "--- python $where the bundle"
        "$bundle/Contents/MacOS/probe" "$interpreter" "$port" 2>&1 || echo "probe exit status $?"
    done
}
build_variant sandboxed "$here/sandboxed.entitlements" ""
build_variant sandboxed_no_server "$here/sandboxed_no_server.entitlements" ""
build_variant direct "$here/direct.entitlements" "--options runtime"

bundle="$scratch/sandboxed.app"
clang -o "$bundle/Contents/MacOS/helper_no_network" "$here/probe.c" -sectcreate __TEXT __info_plist "$here/helper_info.plist"
codesign --force --sign - --entitlements "$here/helper_no_network.entitlements" "$bundle/Contents/MacOS/helper_no_network" 2>&1 | grep -v "replacing existing signature" || true
clang -o "$bundle/Contents/MacOS/helper_inherit" "$here/probe.c" -sectcreate __TEXT __info_plist "$here/helper_info.plist"
codesign --force --sign - --entitlements "$here/helper_inherit.entitlements" "$bundle/Contents/MacOS/helper_inherit" 2>&1 | grep -v "replacing existing signature" || true
codesign --force --sign - --entitlements "$here/sandboxed.entitlements" "$bundle" 2>&1 | grep -v "replacing existing signature" || true
echo "=== sandboxed parent spawning a helper signed with app-sandbox and no network entitlement"
"$bundle/Contents/MacOS/probe" --child "$bundle/Contents/MacOS/helper_no_network" "$bundle/Contents/Resources/python/bin/python3.11" "$port" 2>&1 || echo "probe exit status $?"
echo "=== sandboxed parent spawning a helper signed with app-sandbox and inherit"
"$bundle/Contents/MacOS/probe" --child "$bundle/Contents/MacOS/helper_inherit" "$bundle/Contents/Resources/python/bin/python3.11" "$port" 2>&1 || echo "probe exit status $?"
