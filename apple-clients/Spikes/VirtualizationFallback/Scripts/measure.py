#!/usr/bin/env python3
"""Measures cold boot, warm run and host memory for the vzspike guest images and prints a summary.

It runs the signed vzspike binary several times per image, reading the JSON that vzspike emits, and samples the VM helper process with the footprint tool.
Usage: measure.py SCRATCH_DIR, with the binary and images already built in that directory.
"""

import json
import statistics
import subprocess
import sys
import time
from pathlib import Path

COLD_RUNS = 10
WARM_RUNS = 30


def run(binary: Path, scratch: Path, initrd: str, command: str, repeat: int = 0, memory: int = 512) -> dict:
    result = subprocess.run(
        [
            str(binary), "--kernel", str(scratch / "Image"), "--initrd", str(scratch / initrd),
            "--workspace", str(scratch / "ws"), "--memory-mb", str(memory), "--timeout", "60",
            "--repeat", str(repeat), "--json", "--", command,
        ],
        capture_output=True,
        text=True,
        check=True,
    )
    return json.loads(result.stdout)


def spread(values: list[float]) -> str:
    return f"median {statistics.median(values):.0f}, min {min(values):.0f}, max {max(values):.0f}"


def helper_pids() -> set[int]:
    output = subprocess.run(["pgrep", "-f", "com.apple.Virtualization.VirtualMachine"], capture_output=True, text=True).stdout
    return {int(line) for line in output.split()}


def footprint_mb(pid: int) -> float:
    output = subprocess.run(["footprint", "-p", str(pid), "--noCategories"], capture_output=True, text=True).stdout
    for line in output.splitlines():
        if "Footprint:" in line:
            number, unit = line.split("Footprint:")[1].split()[:2]
            return float(number) * {"KB": 1 / 1024, "MB": 1, "GB": 1024}[unit]
    return -1.0


def sample_helper(binary: Path, scratch: Path, initrd: str, command: str, memory: int) -> dict[str, float]:
    before = helper_pids()
    process = subprocess.Popen(
        [
            str(binary), "--kernel", str(scratch / "Image"), "--initrd", str(scratch / initrd),
            "--workspace", str(scratch / "ws"), "--memory-mb", str(memory), "--timeout", "60", "--", command,
        ],
        stdout=subprocess.DEVNULL,
    )
    time.sleep(0.8)
    new = helper_pids() - before
    after_boot = max((footprint_mb(pid) for pid in new), default=-1.0)
    time.sleep(3.5)
    after_work = max((footprint_mb(pid) for pid in new), default=-1.0)
    process.wait()
    return {"footprint_mb_1s_after_launch": after_boot, "footprint_mb_after_command": after_work}


def main() -> None:
    scratch = Path(sys.argv[1])
    binary = scratch / "swiftpm/release/vzspike"
    sizes = {name: (scratch / name).stat().st_size for name in ("Image", "initramfs-spike.gz", "initramfs-py.gz")}
    print("sizes (bytes):", json.dumps(sizes))
    for label, initrd in (("alpine base", "initramfs-spike.gz"), ("alpine plus python3", "initramfs-py.gz")):
        runs = [run(binary, scratch, initrd, "true") for _ in range(COLD_RUNS)]
        print(f"[{label}] cold, {COLD_RUNS} runs, milliseconds")
        print("  vm start call:", spread([item["vm_start_ms"] for item in runs]))
        print("  launch to guest ready:", spread([item["ready_ms"] for item in runs]))
        print("  launch to first command result:", spread([item["first_command_ms"] for item in runs]))
        warm = run(binary, scratch, initrd, "true", repeat=WARM_RUNS)["warm_run_ms"]
        print(f"[{label}] warm true, {WARM_RUNS} runs:", spread(warm))
    python_cold = run(binary, scratch, "initramfs-py.gz", "python3 -c 'import json,sqlite3,ssl'")
    print("[python] cold first import ms:", f"{python_cold['first_command_ms'] - python_cold['ready_ms']:.0f}")
    python_warm = run(binary, scratch, "initramfs-py.gz", "python3 -c 'import json,sqlite3,ssl'", repeat=WARM_RUNS)["warm_run_ms"]
    print(f"[python] warm import, {WARM_RUNS} runs:", spread(python_warm))
    for memory in (512, 1024):
        print(f"[host memory, guest {memory} MB, python allocating 200 MB]", sample_helper(binary, scratch, "initramfs-py.gz", "python3 -c 'b=bytearray(200*1024*1024);b[::4096]=b\"x\"*len(b[::4096]);import time;time.sleep(9)'", memory))
    print("[host memory, guest 512 MB, idle]", sample_helper(binary, scratch, "initramfs-spike.gz", "sleep 9", 512))


if __name__ == "__main__":
    main()
