#!/usr/bin/env python3
"""Wrap a statically linked AArch64 ELF in a relocatable PE32+ EFI image.

The ELF must be linked at RVA 0x1000 with `--emit-relocs`. Every absolute
64-bit reference becomes a PE base relocation, so firmware can load the image
anywhere. Any other absolute relocation is rejected.
"""
from __future__ import annotations

import argparse
from pathlib import Path
import struct
import sys

PAGE = 0x1000
FILE_ALIGN = 0x200
IMAGE_BASE = 0x1_0000_0000
SHT_PROGBITS, SHT_SYMTAB, SHT_RELA, SHT_NOBITS = 1, 2, 4, 8
SHF_ALLOC = 2
SHN_ABS = 0xFFF1
R_ABS64 = 257
# Absolute relocation types that cannot be expressed as DIR64 fixups.
UNSUPPORTED = {258, 259, *range(263, 273)}

SECTIONS = {  # ELF name: (PE name, characteristics)
    ".text": (b".text", 0x60000020),
    ".rodata": (b".rdata", 0x40000040),
    ".data": (b".data", 0xC0000040),
}


class ConvertError(Exception):
    pass


def align(value: int, to: int) -> int:
    return (value + to - 1) & ~(to - 1)


def parse(elf: bytes):
    if elf[:6] != b"\x7fELF\x02\x01" or struct.unpack_from("<H", elf, 18)[0] != 183:
        raise ConvertError("expected a little-endian AArch64 ELF64 file")
    entry, = struct.unpack_from("<Q", elf, 24)
    shoff, = struct.unpack_from("<Q", elf, 40)
    shentsize, shnum, shstrndx = struct.unpack_from("<HHH", elf, 58)
    raw = [struct.unpack_from("<IIQQQQIIQQ", elf, shoff + i * shentsize) for i in range(shnum)]
    strtab = raw[shstrndx][4]
    sections = []
    for name, kind, flags, addr, off, size, link, info, _, entsize in raw:
        end = elf.index(b"\0", strtab + name)
        sections.append(dict(name=elf[strtab + name:end].decode(), kind=kind, flags=flags,
                             addr=addr, off=off, size=size, link=link, info=info))
    return entry, sections


def relocations(elf: bytes, sections) -> list[int]:
    fixups = []
    seen_rela = False
    for sec in sections:
        if sec["kind"] != SHT_RELA:
            continue
        seen_rela = True
        target = sections[sec["info"]]
        if not target["flags"] & SHF_ALLOC:
            continue
        symtab = sections[sec["link"]]
        for pos in range(sec["off"], sec["off"] + sec["size"], 24):
            offset, info, _ = struct.unpack_from("<QQq", elf, pos)
            kind, sym = info & 0xFFFFFFFF, info >> 32
            if kind in UNSUPPORTED:
                raise ConvertError(f"unsupported absolute relocation {kind} at {offset:#x}")
            if kind != R_ABS64:
                continue
            shndx, = struct.unpack_from("<H", elf, symtab["off"] + sym * 24 + 6)
            if shndx == SHN_ABS:
                continue
            if target["name"] != ".data":
                raise ConvertError(f"absolute pointer in read-only section {target['name']}")
            fixups.append(offset)
    if not seen_rela:
        raise ConvertError("ELF has no relocations; link with --emit-relocs")
    return sorted(set(fixups))


def reloc_table(fixups: list[int]) -> bytes:
    pages: dict[int, list[int]] = {}
    for rva in fixups:
        pages.setdefault(rva & ~(PAGE - 1), []).append(0xA000 | (rva & (PAGE - 1)))
    if not pages:
        # Some firmware refuses images without a relocation directory.
        pages[PAGE] = [0, 0]
    out = b""
    for page, entries in sorted(pages.items()):
        if len(entries) % 2:
            entries.append(0)
        out += struct.pack(f"<II{len(entries)}H", page, 8 + 2 * len(entries), *entries)
    return out


def convert(elf: bytes) -> bytes:
    entry, sections = parse(elf)
    fixups = relocations(elf, sections)
    by_name = {s["name"]: s for s in sections if s["flags"] & SHF_ALLOC and s["size"]}
    unknown = set(by_name) - set(SECTIONS) - {".bss"}
    if unknown:
        raise ConvertError(f"unexpected sections: {sorted(unknown)}")

    out = []  # [name, rva, vsize, data, flags]
    for name, (pe_name, flags) in SECTIONS.items():
        sec = by_name.get(name)
        if sec:
            data = bytearray(elf[sec["off"]:sec["off"] + sec["size"]])
            out.append([pe_name, sec["addr"], sec["size"], data, flags])
    bss = by_name.get(".bss")
    if bss:
        if out[-1][0] == b".data":
            out[-1][2] = bss["addr"] + bss["size"] - out[-1][1]
        else:
            out.append([b".data", bss["addr"] & ~(PAGE - 1),
                        bss["size"] + (bss["addr"] & (PAGE - 1)), bytearray(), 0xC0000040])
    for _, rva, _, data, _ in out:
        for fix in fixups:
            if rva <= fix < rva + len(data):
                value, = struct.unpack_from("<Q", data, fix - rva)
                struct.pack_into("<Q", data, fix - rva, value + IMAGE_BASE)

    reloc = reloc_table(fixups)
    reloc_rva = align(out[-1][1] + out[-1][2], PAGE)
    out.append([b".reloc", reloc_rva, len(reloc), bytearray(reloc), 0x42000040])
    image_size = align(reloc_rva + len(reloc), PAGE)

    headers_size = FILE_ALIGN * 2
    table, body = b"", b""
    for name, rva, vsize, data, flags in out:
        raw_size = align(len(data), FILE_ALIGN)
        raw_ptr = headers_size + len(body) if raw_size else 0
        table += struct.pack("<8sIIIIIIHHI", name, vsize, rva, raw_size, raw_ptr, 0, 0, 0, 0, flags)
        body += bytes(data) + bytes(raw_size - len(data))

    code_size = align(len(out[0][3]), FILE_ALIGN)
    directories = [(0, 0)] * 16
    directories[5] = (reloc_rva, len(reloc))
    optional = struct.pack(
        "<HBBIIIIIQIIHHHHHHIIIIHHQQQQII",
        0x20B, 0, 0, code_size, len(body) - code_size, 0, entry, out[0][1],
        IMAGE_BASE, PAGE, FILE_ALIGN, 0, 0, 0, 0, 0, 0, 0,
        image_size, headers_size, 0,
        10,      # EFI application
        0x0140,  # DYNAMIC_BASE | NX_COMPAT
        0x100000, 0x10000, 0x100000, 0x10000, 0, 16,
    ) + b"".join(struct.pack("<II", *d) for d in directories)
    coff = struct.pack("<HHIIIHH", 0xAA64, len(out), 0, 0, 0, len(optional), 0x0022)
    dos = b"MZ" + bytes(58) + struct.pack("<I", 64)
    header = dos + b"PE\0\0" + coff + optional + table
    if len(header) > headers_size:
        raise ConvertError("PE headers overflow")
    return header + bytes(headers_size - len(header)) + body


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("elf", type=Path)
    parser.add_argument("efi", type=Path)
    args = parser.parse_args()
    try:
        args.efi.write_bytes(convert(args.elf.read_bytes()))
    except (ConvertError, struct.error) as error:
        print(f"elf_to_efi: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
