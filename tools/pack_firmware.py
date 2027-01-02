#!/usr/bin/env python3
"""Pack device firmware into the ustar archive that the bring-up kernel
reads as its initial RAM disk.

    pack_firmware.py -o fw.tar --root /lib/firmware qcom/gen80100_sqe.fw qca/
    pack_firmware.py -o fw.tar --add qcom/glymur/cdsp.mbn=./qccdsp8480.mbn

Paths are relative to --root and keep that name in the archive. A directory
adds every file below it. Compressed .zst and .xz files are unpacked.
"""
from __future__ import annotations

import argparse
import io
import lzma
from pathlib import Path, PurePosixPath
import shutil
import subprocess
import sys
import tarfile


class PackError(Exception):
    pass


def unpack(path: Path) -> tuple[str, bytes]:
    data = path.read_bytes()
    if path.suffix == ".xz":
        try:
            return ".xz", lzma.decompress(data)
        except lzma.LZMAError as e:
            raise PackError(f"{path}: {e}") from None
    if path.suffix == ".zst":
        tool = shutil.which("zstd")
        if not tool:
            raise PackError(f"{path} is zstd-compressed and zstd is not installed")
        r = subprocess.run([tool, "-dcq"], input=data, capture_output=True)
        if r.returncode:
            raise PackError(f"{path}: {r.stderr.decode(errors='replace').strip()}")
        return ".zst", r.stdout
    return "", data


def check_name(name: str) -> str:
    p = PurePosixPath(name)
    if not name or p.is_absolute() or ".." in p.parts or not name.isascii() or "\\" in name:
        raise PackError(f"unusable firmware name {name!r}")
    return str(p)


def find(root: Path, name: str) -> Path:
    for suffix in ("", ".zst", ".xz"):
        p = root / (name + suffix)
        if p.exists():
            return p
    raise PackError(f"{name} is not in {root}")


def collect(root: Path | None, names: list[str], extra: list[str]) -> dict[str, bytes]:
    files: dict[str, bytes] = {}

    def add(name: str, path: Path):
        suffix, data = unpack(path)
        name = check_name(name.removesuffix(suffix) if suffix else name)
        if name in files and files[name] != data:
            raise PackError(f"{name} was given twice with different contents")
        files[name] = data

    if names and root is None:
        raise PackError("--root is needed for relative names")
    for n in names:
        p = find(root, check_name(n.rstrip("/")))
        if p.is_dir():
            for f in sorted(p.rglob("*")):
                if f.is_file():
                    add(f.relative_to(root).as_posix(), f)
        else:
            add(p.relative_to(root).as_posix(), p)
    for e in extra:
        name, eq, src = e.partition("=")
        if not eq or not Path(src).is_file():
            raise PackError(f"--add needs NAME=FILE with an existing file, got {e!r}")
        add(name, Path(src))
    if not files:
        raise PackError("no firmware selected")
    return files


def pack(files: dict[str, bytes]) -> bytes:
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode="w", format=tarfile.USTAR_FORMAT) as t:
        for name in sorted(files):
            info = tarfile.TarInfo(name)
            info.size, info.mode, info.mtime = len(files[name]), 0o644, 0
            try:
                t.addfile(info, io.BytesIO(files[name]))
            except ValueError:
                raise PackError(f"{name} is too long for a ustar archive") from None
    return out.getvalue()


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("-o", "--output", required=True, type=Path)
    ap.add_argument("--root", type=Path, help="firmware directory laid out like /lib/firmware")
    ap.add_argument("--add", action="append", default=[], metavar="NAME=FILE")
    ap.add_argument("names", nargs="*")
    a = ap.parse_args(argv)
    try:
        files = collect(a.root, a.names, a.add)
        a.output.write_bytes(pack(files))
    except (PackError, OSError) as e:
        print(f"pack_firmware: {e}", file=sys.stderr)
        return 1
    print(f"{a.output}: {len(files)} files, {sum(map(len, files.values()))} bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
