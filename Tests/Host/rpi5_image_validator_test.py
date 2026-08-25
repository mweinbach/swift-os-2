#!/usr/bin/env python3
from __future__ import annotations

from contextlib import redirect_stderr, redirect_stdout
import importlib.util
import io
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location(
    "swiftos_rpi5_image_validator",
    ROOT / "tools" / "validate_rpi5_image.py",
)
assert SPEC is not None and SPEC.loader is not None
VALIDATOR = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(VALIDATOR)

IMAGE_ADDRESS = 0x80000
RESET_ADDRESS = 0x81000
RUNTIME_SIZE = 0x4000
RAW_SIZE = 0x3200


def valid_image(size: int = RAW_SIZE, runtime_size: int = RUNTIME_SIZE) -> bytearray:
    image = bytearray(size)
    struct.pack_into("<I", image, 0, 0x14000400)
    struct.pack_into("<I", image, 4, 0xD503201F)
    struct.pack_into("<QQQ", image, 8, IMAGE_ADDRESS, runtime_size, 2)
    image[56:60] = b"ARM\x64"
    image[0x1000:0x1004] = b"BOOT"
    image[0x2000:0x2004] = b"KERN"
    image[0x3000:0x3004] = b"USER"
    return image


def make_elf(
    image: bytes,
    *,
    machine: int = 183,
    entry: int = IMAGE_ADDRESS,
    physical_address: int = IMAGE_ADDRESS,
    virtual_address: int = IMAGE_ADDRESS,
    memory_size: int = RUNTIME_SIZE,
    file_size: int | None = None,
) -> bytes:
    ident = b"\x7fELF\x02\x01\x01" + bytes(9)
    header = struct.pack(
        "<16sHHIQQQIHHHHHH",
        ident,
        2,
        machine,
        1,
        entry,
        64,
        0,
        0,
        64,
        56,
        1,
        0,
        0,
        0,
    )
    program_header = struct.pack(
        "<IIQQQQQQ",
        1,
        5,
        0x1000,
        virtual_address,
        physical_address,
        len(image) if file_size is None else file_size,
        memory_size,
        0x1000,
    )
    return header + program_header + bytes(0x1000 - len(header) - len(program_header)) + image


class RaspberryPiImageValidatorTests(unittest.TestCase):
    def setUp(self) -> None:
        self.directory = tempfile.TemporaryDirectory(prefix="swiftos-rpi5-image-")
        self.addCleanup(self.directory.cleanup)
        self.kernel = Path(self.directory.name) / "swiftos-rpi5.elf"
        self.image = Path(self.directory.name) / "kernel8.img"
        self.symbols = {
            "rpi5_image_entry": IMAGE_ADDRESS,
            "__image_start": IMAGE_ADDRESS,
            "__image_end": IMAGE_ADDRESS + RUNTIME_SIZE,
            "__image_size": RUNTIME_SIZE,
            "_start": RESET_ADDRESS,
            "__dma_scratch_start": RESET_ADDRESS,
            "__dma_scratch_end": RESET_ADDRESS + 0x1000,
            "__kernel_rodata_start": IMAGE_ADDRESS + 0x2000,
            "__kernel_rodata_end": IMAGE_ADDRESS + 0x2100,
            "__user_rodata_start": IMAGE_ADDRESS + 0x3000,
            "__user_rodata_end": IMAGE_ADDRESS + 0x3080,
            "RPI5_BCM_HIGH_MMIO_L1_DESCRIPTOR": 0x0060001040000401,
        }
        self.sections = {
            ".image_header": (64, IMAGE_ADDRESS),
            ".text": (0x1000, RESET_ADDRESS),
            ".rodata": (0x100, IMAGE_ADDRESS + 0x2000),
            ".user_rodata": (0x80, IMAGE_ADDRESS + 0x3000),
        }

    def output(self, *command: str) -> str:
        if command[0] == "file":
            return (
                f"{self.kernel}: ELF 64-bit LSB executable, ARM aarch64, "
                "version 1 (SYSV), statically linked\n"
            )
        if command[1] == "-f":
            return "architecture: aarch64\nstart address: 0x0000000000080000\n"
        if command[1] == "-h":
            return "Sections:\nIdx Name Size VMA Type\n" + "".join(
                f"{index:3d} {name:20s} {size:08x} {address:016x} DATA\n"
                for index, (name, (size, address)) in enumerate(
                    self.sections.items(), start=1
                )
            )
        if command[1] == "-u":
            return ""
        if command[1] == "-n":
            return "".join(
                f"{value:016x} A {name}\n"
                for name, value in sorted(
                    self.symbols.items(), key=lambda item: item[1]
                )
            )
        self.fail(f"unexpected tool command: {command!r}")

    def run_validator(
        self,
        image: bytes | bytearray,
        *,
        elf: bytes | None = None,
        tool_error: Exception | None = None,
    ) -> tuple[int, str, str]:
        self.kernel.write_bytes(make_elf(image) if elf is None else elf)
        self.image.write_bytes(image)
        stdout = io.StringIO()
        stderr = io.StringIO()
        output = mock.Mock(side_effect=tool_error or self.output)
        with mock.patch.object(VALIDATOR, "output", output), mock.patch.object(
            sys,
            "argv",
            ["validate_rpi5_image.py", str(self.kernel), str(self.image)],
        ), redirect_stdout(stdout), redirect_stderr(stderr):
            status = VALIDATOR.main()
        return status, stdout.getvalue(), stderr.getvalue()

    def assert_rejected(
        self,
        image: bytes | bytearray,
        expected_message: str,
        *,
        elf: bytes | None = None,
    ) -> None:
        status, _, stderr = self.run_validator(image, elf=elf)
        self.assertEqual(status, 1, stderr)
        self.assertIn(expected_message, stderr)
        self.assertNotIn("Traceback", stderr)

    def test_accepts_exact_elf_backed_firmware_image(self) -> None:
        status, stdout, stderr = self.run_validator(valid_image())
        self.assertEqual(status, 0, stderr)
        self.assertIn("entry=0x80000, reset=0x81000", stdout)

    def test_rejects_nonbranch_firmware_entry(self) -> None:
        image = valid_image()
        struct.pack_into("<I", image, 0, 0xD503201F)
        self.assert_rejected(image, "entry instruction")

    def test_rejects_negative_firmware_entry_branch(self) -> None:
        image = valid_image()
        struct.pack_into("<I", image, 0, 0x17FFFFFF)
        self.assert_rejected(image, "entry branch")

    def test_rejects_firmware_entry_inside_header(self) -> None:
        image = valid_image()
        struct.pack_into("<I", image, 0, 0x14000001)
        self.assert_rejected(image, "entry branch")

    def test_rejects_firmware_entry_past_raw_image(self) -> None:
        image = valid_image()
        struct.pack_into("<I", image, 0, 0x14000800)
        self.assert_rejected(image, "entry branch")

    def test_rejects_entry_that_skips_linked_reset(self) -> None:
        image = valid_image()
        struct.pack_into("<I", image, 0, 0x14000401)
        self.assert_rejected(image, "does not target _start")

    def test_rejects_reserved_image_flag_bits(self) -> None:
        image = valid_image()
        struct.pack_into("<Q", image, 24, 0x12)
        self.assert_rejected(image, "flags 0x12")

    def test_rejects_unaligned_runtime_reservation(self) -> None:
        image = valid_image()
        struct.pack_into("<Q", image, 16, RUNTIME_SIZE + 1)
        self.assert_rejected(image, "not 4 KiB aligned")

    def test_rejects_oversized_runtime_reservation(self) -> None:
        image = valid_image()
        struct.pack_into("<Q", image, 16, 32 * 1024 * 1024 + 0x1000)
        self.assert_rejected(image, "32 MiB")

    def test_rejects_runtime_size_that_disagrees_with_linker(self) -> None:
        image = valid_image()
        struct.pack_into("<Q", image, 16, RUNTIME_SIZE + 0x1000)
        self.assert_rejected(image, "__image_size")

    def test_rejects_nonzero_reserved_header_fields(self) -> None:
        for offset, format in ((32, "<Q"), (40, "<Q"), (48, "<Q"), (60, "<I")):
            with self.subTest(offset=offset):
                image = valid_image()
                struct.pack_into(format, image, offset, 1)
                self.assert_rejected(image, f"reserved Image header field at byte {offset}")

    def test_rejects_corrupt_raw_payload(self) -> None:
        original = valid_image()
        image = bytearray(original)
        image[0x1002] ^= 0xFF
        self.assert_rejected(image, "does not match ELF", elf=make_elf(original))

    def test_rejects_raw_trailing_bytes_not_in_elf(self) -> None:
        original = valid_image()
        image = original + bytearray(b"trailer")
        self.assert_rejected(image, "initialized ELF image", elf=make_elf(original))

    def test_rejects_wrong_elf_architecture(self) -> None:
        image = valid_image()
        self.assert_rejected(image, "AArch64", elf=make_elf(image, machine=62))

    def test_rejects_wrong_binary_elf_entry(self) -> None:
        image = valid_image()
        self.assert_rejected(image, "ELF entry", elf=make_elf(image, entry=RESET_ADDRESS))

    def test_rejects_truncated_elf_header(self) -> None:
        self.assert_rejected(valid_image(), "ELF header", elf=b"\x7fELF")

    def test_rejects_program_header_outside_elf(self) -> None:
        image = valid_image()
        elf = bytearray(make_elf(image))
        struct.pack_into("<Q", elf, 32, len(elf))
        self.assert_rejected(image, "program header table", elf=elf)

    def test_rejects_segment_larger_than_memory(self) -> None:
        image = valid_image()
        self.assert_rejected(
            image,
            "file size exceeds its memory size",
            elf=make_elf(image, memory_size=len(image) - 1),
        )

    def test_rejects_segment_content_outside_elf(self) -> None:
        image = valid_image()
        self.assert_rejected(
            image,
            "segment extends beyond the ELF file",
            elf=make_elf(image, file_size=len(image) + 1),
        )

    def test_rejects_nonidentity_mapped_elf_segment(self) -> None:
        image = valid_image()
        self.assert_rejected(
            image,
            "virtual and physical addresses differ",
            elf=make_elf(image, virtual_address=IMAGE_ADDRESS + 0x1000),
        )

    def test_rejects_segment_outside_linked_image(self) -> None:
        image = valid_image()
        self.assert_rejected(
            image,
            "outside the linked image",
            elf=make_elf(
                image,
                physical_address=IMAGE_ADDRESS + 0x1000,
                virtual_address=IMAGE_ADDRESS + 0x1000,
            ),
        )

    def test_rejects_orphaned_swift_module_hash_section(self) -> None:
        self.sections[".swift_modhash"] = (16, IMAGE_ADDRESS + 0x3080)
        self.assert_rejected(valid_image(), "orphan .swift_modhash")

    def test_rejects_missing_kernel_readonly_section(self) -> None:
        del self.sections[".rodata"]
        self.assert_rejected(valid_image(), "missing .rodata section")

    def test_rejects_readonly_section_with_mismatched_linker_bounds(self) -> None:
        self.symbols["__kernel_rodata_end"] += 1
        self.assert_rejected(valid_image(), ".rodata does not match its linker-owned bounds")

    def test_rejects_overlapping_kernel_and_user_readonly_ranges(self) -> None:
        self.symbols["__user_rodata_start"] = IMAGE_ADDRESS + 0x2080
        self.symbols["__user_rodata_end"] = IMAGE_ADDRESS + 0x2100
        self.sections[".user_rodata"] = (0x80, IMAGE_ADDRESS + 0x2080)
        self.assert_rejected(valid_image(), "kernel and user read-only ranges overlap")

    def test_rejects_shared_kernel_and_user_readonly_page(self) -> None:
        self.symbols["__user_rodata_start"] = IMAGE_ADDRESS + 0x2100
        self.symbols["__user_rodata_end"] = IMAGE_ADDRESS + 0x2180
        self.sections[".user_rodata"] = (0x80, IMAGE_ADDRESS + 0x2100)
        self.assert_rejected(valid_image(), "share a 4 KiB page")

    def test_reports_failed_inspection_tool_without_traceback(self) -> None:
        error = subprocess.CalledProcessError(
            1,
            ["llvm-objdump", "-f", str(self.kernel)],
            output="LLVM object header is truncated\n",
        )
        status, _, stderr = self.run_validator(valid_image(), tool_error=error)
        self.assertEqual(status, 1)
        self.assertIn("LLVM object header is truncated", stderr)
        self.assertNotIn("Traceback", stderr)

    def test_reports_missing_image_without_traceback(self) -> None:
        self.kernel.write_bytes(make_elf(valid_image()))
        stderr = io.StringIO()
        with mock.patch.object(VALIDATOR, "output", side_effect=self.output), mock.patch.object(
            sys,
            "argv",
            ["validate_rpi5_image.py", str(self.kernel), str(self.image)],
        ), redirect_stderr(stderr):
            status = VALIDATOR.main()
        self.assertEqual(status, 1)
        self.assertIn("kernel8.img", stderr.getvalue())
        self.assertNotIn("Traceback", stderr.getvalue())


if __name__ == "__main__":
    unittest.main(verbosity=2)
