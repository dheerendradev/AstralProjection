#!/usr/bin/env python3
"""Builds the guest kernel and initramfs for the Virtualization.framework spike from the official Alpine aarch64 netboot release.

It verifies the netboot tarball against its pinned SHA-256, unwraps the EFI zboot kernel into a raw arm64 Image, and appends Guest/spike-init plus optional apk packages as a second cpio.
vzspike boots the resulting Image and initramfs-spike.gz.
"""

import argparse
import base64
import gzip
import hashlib
import io
import os
import re
import struct
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
import zlib
from pathlib import Path

ALPINE_VERSION = "3.24.4"
ALPINE_BRANCH = "v3.24"
NETBOOT_SHA256 = "9d10f909d41b8393a80a645e9e2af761fcb1f29b986799edeedfa269c359745e"
MIRROR = "https://dl-cdn.alpinelinux.org/alpine"
REPOSITORIES = ("main", "community")
MERGED_USR = {"lib": "usr/lib", "bin": "usr/bin", "sbin": "usr/sbin"}
SKIPPED_PACKAGES = {"busybox", "apk-tools", "alpine-baselayout", "alpine-baselayout-data"}


def fetch(url: str, destination: Path) -> Path:
    if not destination.exists():
        with urllib.request.urlopen(url, timeout=120) as response, destination.open("wb") as handle:
            while block := response.read(1 << 20):
                handle.write(block)
    return destination


def sha256_of(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while block := handle.read(1 << 20):
            digest.update(block)
    return digest.hexdigest()


def unwrap_zboot(vmlinuz: bytes) -> bytes:
    if vmlinuz[4:8] != b"zimg" or vmlinuz[0x18:0x1C] != b"gzip":
        raise SystemExit("kernel is not a gzip EFI zboot image")
    offset, size = struct.unpack("<II", vmlinuz[8:16])
    image = zlib.decompress(vmlinuz[offset : offset + size], 31)
    if image[0x38:0x3C] != b"ARMd":
        raise SystemExit("decompressed kernel lacks the arm64 Image magic")
    return image


def split_gzip_streams(data: bytes) -> list[bytes]:
    streams = []
    remaining = data
    while remaining:
        decompressor = zlib.decompressobj(31)
        decompressor.decompress(remaining)
        used = len(remaining) - len(decompressor.unused_data)
        streams.append(remaining[:used])
        remaining = decompressor.unused_data
    return streams


def load_index(repository: str, directory: Path, key: bytes) -> dict[str, dict[str, str]]:
    path = fetch(f"{MIRROR}/{ALPINE_BRANCH}/{repository}/aarch64/APKINDEX.tar.gz", directory / f"APKINDEX-{repository}.tgz")
    streams = split_gzip_streams(path.read_bytes())
    signature = tarfile.open(fileobj=io.BytesIO(gzip.decompress(streams[0]))).extractfile(".SIGN.RSA.alpine-devel@lists.alpinelinux.org-616ae350.rsa.pub").read()
    with tempfile.TemporaryDirectory() as scratch:
        (Path(scratch) / "key.pub").write_bytes(key)
        (Path(scratch) / "sig").write_bytes(signature)
        (Path(scratch) / "data").write_bytes(streams[1])
        subprocess.run(
            ["openssl", "dgst", "-sha1", "-verify", f"{scratch}/key.pub", "-signature", f"{scratch}/sig", f"{scratch}/data"],
            check=True,
            capture_output=True,
        )
    text = gzip.decompress(streams[1])
    member = tarfile.open(fileobj=io.BytesIO(text)).extractfile("APKINDEX").read().decode()
    packages = {}
    for block in member.split("\n\n"):
        fields = dict(line.split(":", 1) for line in block.splitlines() if ":" in line)
        if "P" in fields:
            fields["repository"] = repository
            packages[fields["P"]] = fields
    return packages


def base_name(token: str) -> str:
    return re.split(r"[<>=~]", token, maxsplit=1)[0]


def resolve(names: list[str], index: dict[str, dict[str, str]]) -> list[dict[str, str]]:
    provides: dict[str, str] = {}
    for package in index.values():
        for token in package.get("p", "").split():
            provides.setdefault(base_name(token), package["P"])
    chosen: dict[str, dict[str, str]] = {}
    queue = list(names)
    while queue:
        name = queue.pop()
        name = name if name in index else provides[name]
        if name in chosen or name in SKIPPED_PACKAGES:
            continue
        chosen[name] = index[name]
        for token in index[name].get("D", "").split():
            if not token.startswith("!"):
                queue.append(base_name(token))
    return list(chosen.values())


def apk_entries(package: dict[str, str], directory: Path):
    filename = f"{package['P']}-{package['V']}.apk"
    path = fetch(f"{MIRROR}/{ALPINE_BRANCH}/{package['repository']}/aarch64/{filename}", directory / filename)
    streams = split_gzip_streams(path.read_bytes())
    control_sha1 = hashlib.sha1(streams[-2]).digest()
    expected = package["C"].removeprefix("Q1")
    if control_sha1 != base64.b64decode(expected):
        raise SystemExit(f"{filename}: control checksum differs from the signed index")
    control = tarfile.open(fileobj=io.BytesIO(gzip.decompress(streams[-2])))
    pkginfo = control.extractfile(".PKGINFO").read().decode()
    datahash = re.search(r"^datahash = ([0-9a-f]{64})$", pkginfo, re.MULTILINE)
    if datahash is None or hashlib.sha256(streams[-1]).hexdigest() != datahash.group(1):
        raise SystemExit(f"{filename}: data stream differs from the datahash in its control section")
    archive = tarfile.open(fileobj=io.BytesIO(gzip.decompress(streams[-1])))
    yield from ((member, archive) for member in archive.getmembers())


class Cpio:
    def __init__(self) -> None:
        self.buffer = io.BytesIO()
        self.inode = 1
        self.paths: set[str] = set()

    def add(self, name: str, mode: int, data: bytes = b"") -> None:
        if name in self.paths:
            return
        parent = name.rpartition("/")[0]
        if parent and parent not in self.paths:
            self.add(parent, 0o040755)
        self.paths.add(name)
        encoded = name.encode() + b"\0"
        header = "070701" + "".join(
            f"{value:08X}"
            for value in (self.inode, mode, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(encoded), 0)
        )
        self.inode += 1
        self.buffer.write(header.encode() + encoded)
        self.buffer.write(b"\0" * (-(110 + len(encoded)) % 4))
        self.buffer.write(data + b"\0" * (-len(data) % 4))

    def finish(self) -> bytes:
        self.add("TRAILER!!!", 0)
        return self.buffer.getvalue()


def target_path(name: str) -> str:
    name = name.lstrip("./")
    head, _, rest = name.partition("/")
    return f"{MERGED_USR[head]}/{rest}" if head in MERGED_USR and rest else name


def add_package(cpio: Cpio, package: dict[str, str], directory: Path) -> int:
    contents: dict[str, bytes] = {}
    count = 0
    for member, archive in apk_entries(package, directory):
        if member.name.startswith(".") or member.isdir():
            continue
        path = target_path(member.name)
        if member.issym():
            cpio.add(path, 0o120777, member.linkname.encode())
        elif member.islnk():
            cpio.add(path, 0o100000 | (member.mode & 0o7777), contents[target_path(member.linkname)])
        elif member.isfile():
            data = archive.extractfile(member).read()
            contents[path] = data
            cpio.add(path, 0o100000 | (member.mode & 0o7777), data)
        count += 1
    return count


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scratch", type=Path, required=True)
    parser.add_argument("--init", type=Path, required=True)
    parser.add_argument("--dhcp-script", type=Path, required=True)
    parser.add_argument("--package", action="append", default=[])
    parser.add_argument("--suffix", default="spike")
    args = parser.parse_args()

    scratch: Path = args.scratch
    downloads = scratch / "dl"
    downloads.mkdir(parents=True, exist_ok=True)
    tarball = fetch(
        f"{MIRROR}/latest-stable/releases/aarch64/alpine-netboot-{ALPINE_VERSION}-aarch64.tar.gz",
        downloads / f"alpine-netboot-{ALPINE_VERSION}-aarch64.tar.gz",
    )
    digest = sha256_of(tarball)
    if digest != NETBOOT_SHA256:
        sys.exit(f"netboot tarball sha256 {digest} differs from the pinned {NETBOOT_SHA256}")
    with tarfile.open(tarball) as archive:
        vmlinuz = archive.extractfile("boot/vmlinuz-virt").read()
        base_initramfs = archive.extractfile("boot/initramfs-virt").read()
    (scratch / "Image").write_bytes(unwrap_zboot(vmlinuz))

    cpio = Cpio()
    cpio.add("spike-init", 0o100755, args.init.read_bytes())
    cpio.add("spike-dhcp", 0o100755, args.dhcp_script.read_bytes())
    layer_files = 0
    packages: list[dict[str, str]] = []
    if args.package:
        with tempfile.TemporaryDirectory() as extracted:
            subprocess.run(
                ["cpio", "-i", "--quiet", "-d", "etc/apk/keys/alpine-devel@lists.alpinelinux.org-616ae350.rsa.pub"],
                input=gzip.decompress(base_initramfs),
                cwd=extracted,
                check=True,
            )
            key = (Path(extracted) / "etc/apk/keys/alpine-devel@lists.alpinelinux.org-616ae350.rsa.pub").read_bytes()
        index: dict[str, dict[str, str]] = {}
        for repository in REPOSITORIES:
            index.update(load_index(repository, downloads, key))
        packages = resolve(args.package, index)
        for package in packages:
            layer_files += add_package(cpio, package, downloads)
    output = scratch / f"initramfs-{args.suffix}.gz"
    output.write_bytes(base_initramfs + gzip.compress(cpio.finish(), 9))
    print(f"kernel {(scratch / 'Image').stat().st_size} bytes, initramfs {output.stat().st_size} bytes")
    for package in sorted(packages, key=lambda item: item["P"]):
        print(f"apk {package['P']}-{package['V']} installed {package['I']} bytes")
    print(f"overlay files {layer_files}, netboot sha256 {digest}", file=sys.stderr)
    os.sync()


if __name__ == "__main__":
    main()
