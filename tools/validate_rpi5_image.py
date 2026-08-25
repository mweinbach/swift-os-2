#!/usr/bin/env python3
from __future__ import annotations

import os
from pathlib import Path
import re
import struct
import subprocess
import sys


IMAGE_LOAD_ADDRESS = 0x80000
RESET_ADDRESS = 0x81000
IMAGE_HEADER_SIZE = 64
PAGE_SIZE = 4096
MAXIMUM_RAW_IMAGE_SIZE = 16 * 1024 * 1024
MAXIMUM_RUNTIME_IMAGE_SIZE = 32 * 1024 * 1024
ELF_HEADER = struct.Struct("<16sHHIQQQIHHHHHH")
ELF_PROGRAM_HEADER = struct.Struct("<IIQQQQQQ")


class ImageContractError(Exception):
    pass


def output(*command: str) -> str:
    return subprocess.check_output(command, text=True, stderr=subprocess.STDOUT)


def fail(message: str) -> int:
    print(f"Pi 5 image contract: {message}", file=sys.stderr)
    return 1


def inspect_elf(data: bytes) -> list[tuple[int, int, int, int, int]]:
    if len(data) < ELF_HEADER.size:
        raise ImageContractError("ELF header is shorter than 64 bytes")

    (
        identity,
        kind,
        machine,
        version,
        entry,
        program_header_offset,
        section_header_offset,
        _,
        header_size,
        program_header_size,
        program_header_count,
        section_header_size,
        section_header_count,
        _,
    ) = ELF_HEADER.unpack_from(data)
    if identity[:4] != b"\x7fELF":
        raise ImageContractError("ELF header has invalid magic")
    if identity[4] != 2 or identity[5] != 1 or identity[6] != 1:
        raise ImageContractError("ELF must be a little-endian, 64-bit AArch64 image")
    if kind != 2 or machine != 183 or version != 1:
        raise ImageContractError("ELF must be an executable AArch64 image")
    if header_size != ELF_HEADER.size:
        raise ImageContractError("ELF header has an invalid size")
    if entry != IMAGE_LOAD_ADDRESS:
        raise ImageContractError("ELF entry is not the Image header at 0x80000")
    if (
        not program_header_count
        or program_header_size != ELF_PROGRAM_HEADER.size
        or program_header_offset < ELF_HEADER.size
        or program_header_offset + program_header_count * program_header_size
        > len(data)
    ):
        raise ImageContractError("ELF program header table is missing or truncated")
    if section_header_count and (
        section_header_size < 64
        or section_header_offset < ELF_HEADER.size
        or section_header_offset + section_header_count * section_header_size
        > len(data)
    ):
        raise ImageContractError("ELF section header table is truncated")

    segments: list[tuple[int, int, int, int, int]] = []
    for index in range(program_header_count):
        offset = program_header_offset + index * program_header_size
        (
            kind,
            flags,
            file_offset,
            virtual_address,
            physical_address,
            file_size,
            memory_size,
            alignment,
        ) = ELF_PROGRAM_HEADER.unpack_from(data, offset)
        if kind != 1:
            continue
        if file_size > memory_size:
            raise ImageContractError("ELF segment file size exceeds its memory size")
        if file_offset > len(data) or file_size > len(data) - file_offset:
            raise ImageContractError("ELF segment extends beyond the ELF file")
        if virtual_address != physical_address:
            raise ImageContractError("ELF segment virtual and physical addresses differ")
        if physical_address + memory_size > 1 << 64:
            raise ImageContractError("ELF segment physical address overflows")
        if alignment > 1 and (
            alignment & (alignment - 1)
            or (virtual_address - file_offset) & (alignment - 1)
        ):
            raise ImageContractError("ELF segment has invalid physical alignment")
        segments.append((physical_address, file_offset, file_size, memory_size, flags))
    if not segments:
        raise ImageContractError("ELF has no loadable segments")
    return segments


def required_symbol(symbols: str, name: str) -> int:
    match = re.search(
        rf"^([0-9a-fA-F]+)\s+\S\s+{re.escape(name)}$",
        symbols,
        re.MULTILINE,
    )
    if not match:
        raise ImageContractError(f"missing required linker symbol {name}")
    return int(match.group(1), 16)


def inspect_readonly_ownership(headers: str, symbols: str) -> None:
    sections: dict[str, tuple[int, int]] = {}
    for line in headers.splitlines():
        match = re.match(
            r"^\s*\d+\s+(\S+)\s+([0-9a-fA-F]+)\s+([0-9a-fA-F]+)(?:\s|$)",
            line,
        )
        if match is None:
            continue
        name = match.group(1)
        if name in sections:
            raise ImageContractError(f"duplicate output section {name}")
        sections[name] = (int(match.group(2), 16), int(match.group(3), 16))

    for name in sections:
        if name == ".swift_modhash" or name.startswith(".swift_modhash."):
            raise ImageContractError(
                f"orphan {name} output section escapes kernel read-only ownership"
            )

    ranges: dict[str, tuple[int, int]] = {}
    for section, prefix in (
        (".rodata", "__kernel_rodata"),
        (".user_rodata", "__user_rodata"),
    ):
        if section not in sections:
            raise ImageContractError(f"missing {section} section")
        size, address = sections[section]
        start = required_symbol(symbols, f"{prefix}_start")
        end = required_symbol(symbols, f"{prefix}_end")
        if not size or end <= start or address != start or address + size != end:
            raise ImageContractError(
                f"{section} does not match its linker-owned bounds"
            )
        ranges[section] = (start, end)

    kernel_start, kernel_end = ranges[".rodata"]
    user_start, user_end = ranges[".user_rodata"]
    if kernel_start < user_end and user_start < kernel_end:
        raise ImageContractError("kernel and user read-only ranges overlap")
    kernel_first_page = kernel_start // PAGE_SIZE
    kernel_last_page = (kernel_end - 1) // PAGE_SIZE
    user_first_page = user_start // PAGE_SIZE
    user_last_page = (user_end - 1) // PAGE_SIZE
    if kernel_first_page <= user_last_page and user_first_page <= kernel_last_page:
        raise ImageContractError("kernel and user read-only ranges share a 4 KiB page")
    if kernel_start & (PAGE_SIZE - 1) or user_start & (PAGE_SIZE - 1):
        raise ImageContractError("kernel and user read-only sections must be page aligned")

    for section, (size, address) in sections.items():
        if section == ".user_rodata" or not size or not address:
            continue
        section_first_page = address // PAGE_SIZE
        section_last_page = (address + size - 1) // PAGE_SIZE
        if section_first_page <= user_last_page and user_first_page <= section_last_page:
            raise ImageContractError(
                f"section {section} shares an EL0-readable .user_rodata page"
            )


def inspect_raw_image(data: bytes) -> tuple[int, int]:
    if len(data) < IMAGE_HEADER_SIZE:
        raise ImageContractError("raw image is shorter than its 64-byte header")
    if len(data) > MAXIMUM_RAW_IMAGE_SIZE:
        raise ImageContractError("raw image exceeds the 16 MiB update staging bound")
    if data[56:60] != b"ARM\x64":
        raise ImageContractError("AArch64 Image magic is missing")

    instruction = struct.unpack_from("<I", data)[0]
    if instruction & 0xFC000000 != 0x14000000:
        raise ImageContractError(
            f"entry instruction 0x{instruction:08x} is not an AArch64 branch"
        )
    immediate = instruction & 0x03FFFFFF
    if immediate & (1 << 25):
        immediate -= 1 << 26
    entry_offset = immediate * 4
    if entry_offset < IMAGE_HEADER_SIZE or entry_offset >= len(data):
        raise ImageContractError(
            f"entry branch offset {entry_offset} is outside the raw image body"
        )

    text_offset, image_size, flags = struct.unpack_from("<QQQ", data, 8)
    if text_offset != IMAGE_LOAD_ADDRESS:
        raise ImageContractError(
            f"text_offset is 0x{text_offset:x}, expected 0x{IMAGE_LOAD_ADDRESS:x}"
        )
    if image_size < len(data):
        raise ImageContractError("declared memory image is smaller than the raw file")
    if image_size > MAXIMUM_RUNTIME_IMAGE_SIZE:
        raise ImageContractError("declared memory image exceeds the 32 MiB restart window")
    if image_size & (PAGE_SIZE - 1):
        raise ImageContractError("declared memory image is not 4 KiB aligned")
    if flags != 0x2:
        raise ImageContractError(
            f"flags 0x{flags:x} do not select exactly little-endian 4 KiB pages"
        )
    for offset in (32, 40, 48):
        value = struct.unpack_from("<Q", data, offset)[0]
        if value:
            raise ImageContractError(
                f"reserved Image header field at byte {offset} is 0x{value:x}"
            )
    reserved = struct.unpack_from("<I", data, 60)[0]
    if reserved:
        raise ImageContractError(
            f"reserved Image header field at byte 60 is 0x{reserved:x}"
        )
    return entry_offset, image_size


def verify_load_segments(
    elf: bytes,
    image: bytes,
    segments: list[tuple[int, int, int, int, int]],
    image_start: int,
    image_end: int,
    reset: int,
) -> None:
    initialized: list[tuple[int, int, int, int]] = []
    executable_header = False
    executable_reset = False
    for address, offset, file_size, memory_size, flags in segments:
        if address < image_start or address + memory_size > image_end:
            raise ImageContractError("ELF loadable segment lies outside the linked image")
        if flags & 1 and address <= image_start < address + file_size:
            executable_header = True
        if flags & 1 and address <= reset < address + file_size:
            executable_reset = True
        if file_size:
            initialized.append(
                (
                    address - image_start,
                    address - image_start + file_size,
                    offset,
                    file_size,
                )
            )

    if not executable_header or not executable_reset:
        raise ImageContractError("Image header and reset body are not executable ELF bytes")
    initialized.sort()
    highest_end = 0
    for start, end, _, _ in initialized:
        if start < highest_end:
            raise ImageContractError("initialized ELF loadable segments overlap")
        highest_end = end
    if highest_end != len(image):
        raise ImageContractError(
            f"raw file is {len(image)} bytes but initialized ELF image is {highest_end}"
        )

    expected = bytearray(highest_end)
    for start, end, offset, file_size in initialized:
        expected[start:end] = elf[offset:offset + file_size]
    if expected != image:
        raise ImageContractError("raw kernel8.img does not match ELF loadable bytes")


def validate(kernel: Path, image: Path, nm: str, objdump: str) -> int:
    elf = kernel.read_bytes()
    segments = inspect_elf(elf)
    if image.stat().st_size > MAXIMUM_RAW_IMAGE_SIZE:
        raise ImageContractError("raw image exceeds the 16 MiB update staging bound")
    data = image.read_bytes()
    entry_offset, image_size = inspect_raw_image(data)

    identity = output("file", str(kernel))
    if "ELF 64-bit LSB executable, ARM aarch64" not in identity:
        raise ImageContractError(f"unexpected ELF: {identity.strip()}")

    headers = output(objdump, "-f", str(kernel))
    entry = re.search(r"start address:\s*0x([0-9a-fA-F]+)", headers)
    if not entry or int(entry.group(1), 16) != IMAGE_LOAD_ADDRESS:
        raise ImageContractError("ELF entry is not the Image header at 0x80000")

    undefined = output(nm, "-u", str(kernel)).strip()
    if undefined:
        raise ImageContractError(f"undefined symbols:\n{undefined}")

    symbols = output(nm, "-n", str(kernel))
    image_start = required_symbol(symbols, "__image_start")
    image_end = required_symbol(symbols, "__image_end")
    linked_image_size = required_symbol(symbols, "__image_size")
    image_entry = required_symbol(symbols, "rpi5_image_entry")
    if image_start != IMAGE_LOAD_ADDRESS or image_entry != image_start:
        raise ImageContractError("Image header is not linked at physical 0x80000")
    if image_end <= image_start or image_end - image_start != linked_image_size:
        raise ImageContractError("linker __image_start/__image_end/__image_size disagree")
    if image_size != linked_image_size:
        raise ImageContractError("declared memory image does not match linker __image_size")

    reset = required_symbol(symbols, "_start")
    if reset != RESET_ADDRESS:
        raise ImageContractError("reset body is not page-aligned at 0x81000")
    if image_start + entry_offset != reset:
        raise ImageContractError("Image entry branch does not target _start")

    descriptor = required_symbol(symbols, "RPI5_BCM_HIGH_MMIO_L1_DESCRIPTOR")
    if descriptor != 0x0060001040000401:
        raise ImageContractError(
            "RPI5_BCM_HIGH_MMIO_L1_DESCRIPTOR does not preserve its identity output address"
        )

    dma_start = required_symbol(symbols, "__dma_scratch_start")
    dma_end = required_symbol(symbols, "__dma_scratch_end")
    if dma_start & (PAGE_SIZE - 1) or dma_end - dma_start != PAGE_SIZE:
        raise ImageContractError("DMA scratch is not one isolated, 4 KiB-aligned page")
    if dma_end > 0x1_0000_0000:
        raise ImageContractError("DMA scratch cannot be encoded in a property mailbox word")

    inspect_readonly_ownership(output(objdump, "-h", str(kernel)), symbols)
    verify_load_segments(elf, data, segments, image_start, image_end, reset)

    print(identity.strip())
    print(
        "Pi 5 image contract: entry=0x80000, reset=0x81000, "
        f"raw={len(data)} bytes, memory={image_size} bytes, 4 KiB pages, "
        f"mailbox-scratch=0x{dma_start:x}"
    )
    print("hardware execution: UNVERIFIED")
    return 0


def main() -> int:
    if len(sys.argv) != 3:
        print("usage: validate_rpi5_image.py KERNEL.ELF KERNEL8.IMG", file=sys.stderr)
        return 2

    kernel = Path(sys.argv[1])
    image = Path(sys.argv[2])
    nm = os.environ.get("LLVM_NM", "llvm-nm")
    objdump = os.environ.get("LLVM_OBJDUMP", "llvm-objdump")

    try:
        return validate(kernel, image, nm, objdump)
    except ImageContractError as error:
        return fail(str(error))
    except subprocess.CalledProcessError as error:
        diagnostic = error.output
        if isinstance(diagnostic, bytes):
            diagnostic = diagnostic.decode(errors="replace")
        diagnostic = diagnostic.strip() if diagnostic else str(error)
        return fail(f"inspection command failed: {diagnostic}")
    except OSError as error:
        return fail(f"unable to inspect image or run a required tool: {error}")


if __name__ == "__main__":
    raise SystemExit(main())
