#!/usr/bin/env python3
from __future__ import annotations

import os
from pathlib import Path
import re
import subprocess
import sys


def output(*command: str) -> str:
    return subprocess.check_output(command, text=True, stderr=subprocess.STDOUT)


def parse_symbols(listing: str) -> dict[str, int]:
    symbols: dict[str, int] = {}
    for line in listing.splitlines():
        match = re.match(r"^([0-9a-fA-F]+)\s+\S\s+(\S+)$", line)
        if match:
            symbols[match.group(2)] = int(match.group(1), 16)
    return symbols


def parse_sections(listing: str) -> dict[str, tuple[int, int]]:
    sections: dict[str, tuple[int, int]] = {}
    for line in listing.splitlines():
        match = re.match(
            r"^\s*\d+\s+(\S+)\s+([0-9a-fA-F]+)\s+([0-9a-fA-F]+)(?:\s|$)",
            line,
        )
        if match:
            sections[match.group(1)] = (
                int(match.group(3), 16),
                int(match.group(2), 16),
            )
    return sections


def read_only_ownership_error(
    sections: dict[str, tuple[int, int]],
    symbols: dict[str, int],
) -> str | None:
    if ".swift_modhash" in sections:
        return "orphan .swift_modhash escapes linker-owned read-only sections"

    ownership = (
        (".rodata", "__kernel_rodata_start", "__kernel_rodata_end"),
        (".user_rodata", "__user_rodata_start", "__user_rodata_end"),
    )
    for section, start_name, end_name in ownership:
        if section not in sections:
            return f"missing linker-owned read-only section {section}"
        if start_name not in symbols or end_name not in symbols:
            return f"missing read-only ownership symbols for {section}"
        address, size = sections[section]
        if symbols[start_name] != address or symbols[end_name] != address + size:
            return f"{section} escapes its declared linker ownership bounds"
        if address & 0xFFF:
            return f"{section} does not start on an isolated 4 KiB page"

    kernel_end = symbols["__kernel_rodata_end"]
    user_start = symbols["__user_rodata_start"]
    if user_start < (kernel_end + 0xFFF) & ~0xFFF:
        return "kernel and EL0 read-only data share a page"

    return None


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: validate_elf.py KERNEL.ELF", file=sys.stderr)
        return 2

    kernel = Path(sys.argv[1])
    nm = os.environ.get("LLVM_NM", "llvm-nm")
    objdump = os.environ.get("LLVM_OBJDUMP", "llvm-objdump")

    identity = output("file", str(kernel))
    if "ELF 64-bit LSB executable, ARM aarch64" not in identity:
        print(f"unexpected kernel artifact: {identity.strip()}", file=sys.stderr)
        return 1

    headers = output(objdump, "-f", str(kernel))
    match = re.search(r"start address:\s*0x([0-9a-fA-F]+)", headers)
    if not match or int(match.group(1), 16) != 0x40080000:
        print(f"unexpected ELF entry point:\n{headers}", file=sys.stderr)
        return 1

    undefined = output(nm, "-u", str(kernel)).strip()
    if undefined:
        print(f"kernel has undefined symbols:\n{undefined}", file=sys.stderr)
        return 1

    symbols = parse_symbols(output(nm, "-n", str(kernel)))
    for required in ("_start", "swiftos_main", "__boot_stack_top"):
        if required not in symbols:
            print(f"missing required symbol: {required}", file=sys.stderr)
            return 1

    sections = parse_sections(output(objdump, "-h", str(kernel)))
    ownership_error = read_only_ownership_error(sections, symbols)
    if ownership_error is not None:
        print(f"invalid read-only section ownership: {ownership_error}", file=sys.stderr)
        return 1

    print(identity.strip())
    print(
        "ELF contract: entry=0x40080000, no undefined symbols, "
        "kernel/EL0 read-only sections isolated"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
