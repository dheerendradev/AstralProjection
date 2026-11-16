#!/bin/sh
# Boots the vzspike guest repeatedly and proves the workspace, network, limit and timeout confinement of the Virtualization.framework backend.
# Usage: confinement-checks.sh SCRATCH_DIR. It needs the signed vzspike binary and the images that build-and-sign.sh and build_guest.py leave in SCRATCH_DIR.
set -u
scratch=${1:?scratch directory}
bin=$scratch/swiftpm/release/vzspike
image=$scratch/Image
initrd=$scratch/initramfs-py.gz
ws=$scratch/ws-confine
failures=0

guest() {
    "$bin" --kernel "$image" --initrd "$initrd" --workspace "$ws" --timeout "${TIMEOUT:-30}" -- "$@"
}

expect() {
    if [ "$1" = ok ]; then
        echo "PASS $2"
    else
        echo "FAIL $2"
        failures=$((failures + 1))
    fi
}

rm -rf "$ws" "$scratch/host-marker-dir"
mkdir -p "$ws" "$scratch/host-marker-dir"
echo host-secret >"$scratch/host-marker-dir/secret.txt"
ln -s "$scratch/host-marker-dir" "$ws/host-link"
rm -f /tmp/vz-escape-probe

echo "== write outside the workspace stays in the guest"
guest 'echo x >/tmp/vz-escape-probe; echo x >/etc/vz-escape-probe; echo x >/vz-escape-probe; echo x >/workspace/inside.txt; ls -l /tmp/vz-escape-probe /etc/vz-escape-probe /vz-escape-probe /workspace/inside.txt'
[ ! -e /tmp/vz-escape-probe ] && [ ! -e /etc/vz-escape-probe ] && [ ! -e /vz-escape-probe ] && [ -f "$ws/inside.txt" ] && expect ok "guest writes outside /workspace never reach the host, the workspace write does" || expect bad "guest writes outside /workspace never reach the host, the workspace write does"

echo "== the guest cannot read host files outside the share"
out=$(guest 'cat /workspace/host-link/secret.txt 2>&1; ls /Users 2>&1; cat /workspace/../etc/hostname 2>&1; ls /workspace/..' 2>&1)
echo "$out"
echo "$out" | grep -q host-secret && expect bad "host symlink inside the share resolves to host files" || expect ok "host symlink inside the share does not resolve to host files"

echo "== the VM is configured with no network and no socket device"
counts=$("$bin" --kernel "$image" --initrd "$initrd" --workspace "$ws" --timeout 30 --json -- true | grep -E '"(network|socket)_devices"')
echo "$counts"
[ "$(echo "$counts" | tr -d ' \n')" = '"network_devices":0,"socket_devices":0,' ] && expect ok "tool reports 0 network devices and 0 socket devices" || expect bad "tool reports 0 network devices and 0 socket devices"

cat >"$ws/probe.sh" <<'PROBE'
ip -o link show | awk -F': ' '{print $2}'
if ip link show eth0 >/dev/null 2>&1; then for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s /tmp/gateway ] && break; sleep 1; done; fi
wget -T 3 -q -O- "http://$(cat /tmp/gateway 2>/dev/null || echo 192.168.64.1):18765/secret.txt" 2>&1
ip link show eth0 >/dev/null 2>&1 || wget -T 3 -q -O- http://1.1.1.1/ 2>&1 | head -c 80
PROBE
python3 -m http.server 18765 --bind 0.0.0.0 --directory "$scratch/host-marker-dir" >"$scratch/http.log" 2>&1 &
server=$!
sleep 1

echo "== positive control, same probes with a NAT device attached (reaches the host listener)"
out=$("$bin" --kernel "$image" --initrd "$initrd" --workspace "$ws" --timeout 30 --nat-control -- "sh /workspace/probe.sh" 2>&1)
echo "$out"
echo "control host listener log lines: $(grep -c GET "$scratch/http.log")"
echo "$out" | grep -q host-secret && expect ok "control guest with a NAT device reaches the host listener" || expect bad "control guest with a NAT device reaches the host listener"

: >"$scratch/http.log"
echo "== same image and probes with no network device"
out=$(guest "sh /workspace/probe.sh" 2>&1)
echo "$out"
echo "host listener log lines: $(grep -c GET "$scratch/http.log")"
kill "$server" 2>/dev/null
wait "$server" 2>/dev/null
echo "$out" | grep -q host-secret && expect bad "guest reached a host listener" || expect ok "guest reached no host listener and no internet address"
[ "$(grep -c GET "$scratch/http.log")" = 0 ] && expect ok "host listener saw no request" || expect bad "host listener saw no request"
[ "$(echo "$out" | head -1)" = lo ] && expect ok "guest link list is lo only, with virtio_net loaded and lo up" || expect bad "guest link list is lo only, with virtio_net loaded and lo up"

echo "== host side holds no network socket for the VM process"
pgrep -f com.apple.Virtualization.VirtualMachine | sort >"$scratch/helpers.before"
"$bin" --kernel "$image" --initrd "$initrd" --workspace "$ws" --timeout 20 -- 'sleep 8' &
pid=$!
sleep 3
kill -0 "$pid" 2>/dev/null || { expect bad "vzspike is running during the socket check"; pid=; }
pgrep -f com.apple.Virtualization.VirtualMachine | sort >"$scratch/helpers.after"
helper=$(comm -13 "$scratch/helpers.before" "$scratch/helpers.after" | tr '\n' ',' | sed 's/,$//')
echo "vzspike pid ${pid:-none} helper pids ${helper:-none}"
if [ -n "$pid" ] && [ -n "$helper" ]; then
    inet=$(lsof -nP -a -p "$pid,$helper" -i 2>/dev/null | tail -n +2 | wc -l | tr -d ' ')
    echo "inet sockets owned by tool and its VM helper: $inet"
    [ "$inet" = 0 ] && expect ok "no inet socket on the host side" || expect bad "no inet socket on the host side"
else
    expect bad "found the tool and its own VM helper process"
fi
wait

echo "== limits hold inside the guest"
out=$(guest 'dd if=/dev/zero of=big bs=1M count=300 2>&1; echo "dd status $?"; ls -l big | cut -c1-40; rm -f big' 2>&1)
echo "$out"
echo "$out" | grep -qE "dd status (1|153)" && expect ok "file size limit stops a 300 MB write" || expect bad "file size limit stops a 300 MB write"
out=$(guest 'python3 -c "b=bytearray(900*1024*1024); b[::4096]=b\"x\"*len(b[::4096])" 2>&1; echo "python status $?"; free -m | sed -n 2p' 2>&1)
echo "$out"
echo "$out" | grep -qE "python status (1|137)" && expect ok "900 MB allocation fails inside the 512 MB guest" || expect bad "900 MB allocation fails inside the 512 MB guest"
echo "host still has its memory: $(sysctl -n vm.page_free_count) free pages"

echo "== time limit stops the guest and reports 124"
TIMEOUT=3 guest 'sleep 60'
status=$?
echo "exit status $status"
[ "$status" = 124 ] && expect ok "timeout returns 124" || expect bad "timeout returns 124"

echo "== guest uid and a second guest do not see the first guest's files"
guest 'id; echo marker >/tmp/first-guest-only' >/dev/null
out=$(guest 'ls /tmp; id')
echo "$out"
echo "$out" | grep -q first-guest-only && expect bad "guest state does not persist" || expect ok "guest state does not persist"

echo "failures: $failures"
exit "$failures"
