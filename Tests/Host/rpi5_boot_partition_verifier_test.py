#!/usr/bin/env python3
from __future__ import annotations

import hashlib
import json
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib


REPOSITORY = Path(__file__).resolve().parents[2]
PACKAGER = REPOSITORY / "Boards/RaspberryPi5/package-boot.sh"
MEDIA_TOOL = REPOSITORY / "tools/build_rpi5_media.py"
VERIFIER = REPOSITORY / "tools/verify_rpi5_boot_partition.py"
sys.path.insert(0, str(Path(__file__).parent))
from rpi5_package_contract import make_firmware_checkout, write_image  # noqa: E402
sys.path.insert(0, str(REPOSITORY / "tools"))
import build_rpi5_media as media  # noqa: E402


def run(*command: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        command,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        check=False,
    )


def require(condition: bool, message: str) -> None:
    if not condition:
        raise AssertionError(message)


def package_fixture(root: Path) -> Path:
    firmware = root / "firmware"
    firmware.mkdir()
    make_firmware_checkout(firmware)
    kernel = root / "kernel8.img"
    write_image(kernel)
    package = root / "package"
    result = run(str(PACKAGER), str(kernel), str(firmware), str(package))
    require(result.returncode == 0, f"package fixture failed: {result.stdout}")
    return package


def build(package: Path, image: Path) -> None:
    result = run(
        sys.executable,
        str(MEDIA_TOOL),
        "build",
        str(package),
        str(image),
        "--total-size-mib",
        "160",
        "--slot-size-mib",
        "64",
        "--kernel-log-block-count",
        "64",
    )
    require(result.returncode == 0, f"media build failed: {result.stdout}")


def verify(
    image: Path,
    *,
    partition_image: bool = False,
    slot: str = "both",
    expected_manifest: Path | None = None,
    should_succeed: bool = True,
) -> dict[str, object] | str:
    command = [sys.executable, str(VERIFIER), str(image)]
    if partition_image:
        command.append("--partition-image")
    command.extend(("--slot", slot))
    if expected_manifest is not None:
        command.extend(("--expected-sha256sums", str(expected_manifest)))
    result = run(*command)
    if should_succeed:
        require(result.returncode == 0,
                f"boot verification failed: {result.stdout}")
        return json.loads(result.stdout)
    require(result.returncode != 0, "corrupt boot payload passed verification")
    return result.stdout


def boot_extent(image: Path, slot: str = "a") -> tuple[int, int]:
    with image.open("rb") as source:
        mbr = source.read(512)
    require(mbr[510:512] == b"\x55\xaa", "fixture MBR is invalid")
    offset = 470 if slot == "a" else 486
    return struct.unpack_from("<II", mbr, offset)


def set_media_layout_fingerprint(image: Path, fingerprint: int) -> None:
    with image.open("r+b") as target:
        mbr = target.read(512)
        data_start, _ = struct.unpack_from("<II", mbr, 502)
        for replica in (0, 1):
            offset = (data_start + replica) * 512 + 64
            target.seek(offset)
            record = bytearray(target.read(160))
            require(len(record) == 160, "boot-control fixture is truncated")
            struct.pack_into("<Q", record, 136, fingerprint)
            struct.pack_into(
                "<I",
                record,
                156,
                zlib.crc32(record[:156]) & 0xFFFF_FFFF,
            )
            target.seek(offset)
            target.write(record)


def set_selector_partition_type(image: Path, partition_type: int) -> None:
    with image.open("r+b") as target:
        target.seek(450)
        target.write(bytes([partition_type]))


def fat_geometry(image: Path, boot_start: int) -> tuple[int, int, int, int]:
    with image.open("rb") as source:
        source.seek(boot_start * 512)
        bpb = source.read(512)
    sectors_per_cluster = bpb[13]
    reserved = struct.unpack_from("<H", bpb, 14)[0]
    fat_count = bpb[16]
    fat_sectors = struct.unpack_from("<I", bpb, 36)[0]
    root_cluster = struct.unpack_from("<I", bpb, 44)[0]
    data_start = boot_start + reserved + fat_count * fat_sectors
    return sectors_per_cluster, reserved, root_cluster, data_start


def cluster_offsets(
    image: Path,
    boot_start: int,
    first_cluster: int,
) -> list[int]:
    sectors_per_cluster, reserved, _, data_start = fat_geometry(
        image,
        boot_start,
    )
    offsets: list[int] = []
    visited: set[int] = set()
    cluster = first_cluster
    with image.open("rb") as source:
        while cluster < 0x0FFF_FFF8:
            require(cluster >= 2 and cluster not in visited,
                    "fixture FAT chain is invalid")
            visited.add(cluster)
            offsets.append(
                (data_start + (cluster - 2) * sectors_per_cluster) * 512
            )
            source.seek((boot_start + reserved) * 512 + cluster * 4)
            encoded = source.read(4)
            require(len(encoded) == 4, "fixture FAT entry is truncated")
            cluster = struct.unpack("<I", encoded)[0] & 0x0FFF_FFFF
    return offsets


def root_directory_offsets(image: Path, boot_start: int) -> list[int]:
    _, _, root_cluster, _ = fat_geometry(image, boot_start)
    return cluster_offsets(image, boot_start, root_cluster)


def add_unrelated_host_metadata(image: Path, boot_start: int) -> None:
    """Mutate FAT bookkeeping and add an untraversable unrelated directory."""

    sectors_per_cluster, _, _, _ = fat_geometry(image, boot_start)
    root_offsets = root_directory_offsets(image, boot_start)
    with image.open("r+b") as target:
        # FAT32 free-cluster counts are advisory and are routinely rewritten by
        # a mounting host. They are deliberately outside semantic verification.
        for fsinfo_sector in (1, 7):
            target.seek((boot_start + fsinfo_sector) * 512 + 488)
            target.write(struct.pack("<I", 12_345))

        root_offset: int | None = None
        root = bytearray()
        insertion: int | None = None
        for candidate_offset in root_offsets:
            target.seek(candidate_offset)
            candidate = bytearray(target.read(sectors_per_cluster * 512))
            for offset in range(0, len(candidate), 32):
                if candidate[offset] == 0:
                    root_offset = candidate_offset
                    root = candidate
                    insertion = offset
                    break
            if insertion is not None:
                break
        require(root_offset is not None and insertion is not None,
                "fixture root directory has no free entry")
        entry = bytearray(32)
        entry[0:11] = b"SPOTLI~1   "
        entry[11] = 0x10
        unrelated_cluster = 60_000
        struct.pack_into("<H", entry, 20, unrelated_cluster >> 16)
        struct.pack_into("<H", entry, 26, unrelated_cluster & 0xFFFF)
        root[insertion:insertion + 32] = entry
        target.seek(root_offset)
        target.write(root)


def add_unmanifested_root_file(
    image: Path,
    boot_start: int,
    short_name: bytes,
) -> None:
    """Add a zero-length firmware-visible root file outside SHA256SUMS."""

    require(len(short_name) == 11, "fixture FAT32 short name is malformed")
    sectors_per_cluster, _, _, _ = fat_geometry(image, boot_start)
    with image.open("r+b") as target:
        for root_offset in root_directory_offsets(image, boot_start):
            target.seek(root_offset)
            directory = bytearray(target.read(sectors_per_cluster * 512))
            for offset in range(0, len(directory), 32):
                if directory[offset] != 0:
                    continue
                entry = bytearray(32)
                entry[0:11] = short_name
                entry[11] = 0x20
                directory[offset:offset + 32] = entry
                target.seek(root_offset)
                target.write(directory)
                return
    raise AssertionError("fixture root directory has no free entry")


def corrupt_kernel(image: Path, boot_start: int) -> None:
    sectors_per_cluster, _, _, data_start = fat_geometry(image, boot_start)
    root_offsets = root_directory_offsets(image, boot_start)
    with image.open("r+b") as target:
        first_cluster: int | None = None
        for root_offset in root_offsets:
            target.seek(root_offset)
            root = target.read(sectors_per_cluster * 512)
            for offset in range(0, len(root), 32):
                entry = root[offset:offset + 32]
                if entry[0] == 0:
                    break
                if entry[0:11] == b"KERNEL8 IMG":
                    first_cluster = (
                        struct.unpack_from("<H", entry, 20)[0] << 16
                        | struct.unpack_from("<H", entry, 26)[0]
                    )
                    break
            if first_cluster is not None:
                break
        require(first_cluster is not None, "kernel fixture entry is missing")
        kernel_offset = (
            data_start + (first_cluster - 2) * sectors_per_cluster
        ) * 512
        target.seek(kernel_offset)
        original = target.read(1)
        require(len(original) == 1, "kernel fixture is truncated")
        target.seek(kernel_offset)
        target.write(bytes([original[0] ^ 0xFF]))


def corrupt_d0_overlay(image: Path, boot_start: int) -> None:
    with image.open("rb") as source:
        source.seek(boot_start * 512)
        boot = source.read(512)
        partition = {
            "start_block": boot_start,
            "block_count": struct.unpack_from("<I", boot, 32)[0],
        }
        reader = media.FAT32Reader(
            source,
            partition,
            canonical_hidden_sectors=True,
        )
        overlay_directory = next(
            (
                entry
                for entry in reader._directory_entries(reader.root_cluster)
                if entry.name == "overlays" and entry.is_directory
            ),
            None,
        )
        require(overlay_directory is not None,
                "BCM2712 D0 fixture overlay directory is missing")
        d0_overlay = next(
            (
                entry
                for entry in reader._directory_entries(
                    overlay_directory.first_cluster
                )
                if entry.name == "bcm2712d0.dtbo" and not entry.is_directory
            ),
            None,
        )
        require(d0_overlay is not None and d0_overlay.byte_count > 4,
                "BCM2712 D0 fixture overlay is missing or truncated")
        overlay_offset = cluster_offsets(
            image,
            boot_start,
            d0_overlay.first_cluster,
        )[0] + 4

    with image.open("r+b") as target:
        target.seek(overlay_offset)
        original = target.read(1)
        require(len(original) == 1, "BCM2712 D0 fixture overlay is truncated")
        target.seek(overlay_offset)
        target.write(bytes([original[0] ^ 0xFF]))


def omit_manifest_entry(
    image: Path,
    boot_start: int,
    omitted_path: str,
) -> None:
    sectors_per_cluster, _, _, _ = fat_geometry(image, boot_start)
    root_offsets = root_directory_offsets(image, boot_start)
    manifest_directory_offset: int | None = None
    manifest_cluster: int | None = None
    manifest_byte_count: int | None = None
    with image.open("rb") as source:
        for root_offset in root_offsets:
            source.seek(root_offset)
            root = source.read(sectors_per_cluster * 512)
            for offset in range(0, len(root), 32):
                entry = root[offset:offset + 32]
                if entry[0] == 0:
                    break
                if entry[0:11] == b"SHA256~1   ":
                    manifest_directory_offset = root_offset + offset
                    manifest_cluster = (
                        struct.unpack_from("<H", entry, 20)[0] << 16
                        | struct.unpack_from("<H", entry, 26)[0]
                    )
                    manifest_byte_count = struct.unpack_from("<I", entry, 28)[0]
                    break
            if manifest_cluster is not None:
                break
    require(
        manifest_directory_offset is not None
            and manifest_cluster is not None
            and manifest_byte_count is not None,
        "SHA256SUMS fixture directory entry is missing",
    )

    manifest_offsets = cluster_offsets(image, boot_start, manifest_cluster)
    cluster_bytes = sectors_per_cluster * 512
    with image.open("r+b") as target:
        chunks: list[bytes] = []
        for offset in manifest_offsets:
            target.seek(offset)
            chunks.append(target.read(cluster_bytes))
        manifest = b"".join(chunks)[:manifest_byte_count]
        lines = manifest.splitlines(keepends=True)
        retained = [
            line for line in lines
            if line.split(b"  ", 1)[1].rstrip(b"\r\n")
                != omitted_path.encode("utf-8")
        ]
        require(len(retained) == len(lines) - 1,
                "manifest fixture does not contain the omitted path")
        rewritten = b"".join(retained)
        require(
            (len(rewritten) + cluster_bytes - 1) // cluster_bytes
                == len(manifest_offsets),
            "manifest fixture would change its FAT cluster-chain length",
        )
        padded = rewritten.ljust(len(manifest_offsets) * cluster_bytes, b"\0")
        for index, offset in enumerate(manifest_offsets):
            target.seek(offset)
            target.write(padded[index * cluster_bytes:(index + 1) * cluster_bytes])
        target.seek(manifest_directory_offset + 28)
        target.write(struct.pack("<I", len(rewritten)))


def enable_manifested_bootloader_update(
    image: Path,
    boot_start: int,
    configuration: str,
) -> None:
    """Keep every manifest checksum valid while enabling an EEPROM update."""

    with image.open("r+b") as target:
        target.seek(boot_start * 512 + 32)
        boot_count = struct.unpack("<I", target.read(4))[0]
        reader = media.FAT32Reader(target, {
            "start_block": boot_start,
            "block_count": boot_count,
        })
        entries = {
            entry.name: entry
            for entry in reader._directory_entries(reader.root_cluster)
        }
        files = reader.files_at_paths([configuration, "SHA256SUMS"])
        original = files[configuration]
        rewritten = original.replace(
            b"bootloader_update=0",
            b"bootloader_update=1",
            1,
        )
        require(
            rewritten != original and len(rewritten) == len(original),
            "configuration fixture has no replaceable EEPROM setting",
        )
        digest = hashlib.sha256(rewritten).hexdigest().encode("ascii")
        lines = files["SHA256SUMS"].splitlines(keepends=True)
        manifest_lines: list[bytes] = []
        replaced = False
        for line in lines:
            if line[66:].rstrip(b"\r\n") == configuration.encode("utf-8"):
                manifest_lines.append(digest + line[64:])
                replaced = True
            else:
                manifest_lines.append(line)
        manifest = b"".join(manifest_lines)
        require(
            replaced and len(manifest) == len(files["SHA256SUMS"]),
            "configuration fixture has no stable manifest entry",
        )

        for path, contents in (
            (configuration, rewritten),
            ("SHA256SUMS", manifest),
        ):
            offsets = cluster_offsets(
                image,
                boot_start,
                entries[path].first_cluster,
            )
            padded = contents.ljust(
                len(offsets) * reader.cluster_bytes,
                b"\0",
            )
            for index, offset in enumerate(offsets):
                target.seek(offset)
                start = index * reader.cluster_bytes
                target.write(padded[start:start + reader.cluster_bytes])


def rewrite_selector_rescue_configuration(
    image: Path,
    *,
    original_setting: bytes,
    replacement_setting: bytes,
) -> None:
    """Rewrite rescue policy without invalidating its manifest or layout."""

    with image.open("r+b") as target:
        mbr = target.read(512)
        selector_start, selector_count = struct.unpack_from("<II", mbr, 454)
        partition = {
            "start_block": selector_start,
            "block_count": selector_count,
        }
        files = media.FAT12SelectorVolume.read_files(target, partition)
        original = files["config.txt"]
        rewritten = original.replace(
            original_setting,
            replacement_setting,
            1,
        )
        require(
            rewritten != original and len(rewritten) == len(original),
            "selector rescue configuration has no same-length policy setting",
        )

        selector = media.FAT12SelectorVolume
        data_start = (
            selector_start
            + selector.reserved_sectors
            + selector.fat_count * selector.fat_sectors
            + selector.root_directory_sectors
        )
        config_cluster = selector.first_file_cluster + 1
        config_offset = (
            data_start + config_cluster - selector.first_file_cluster
        ) * 512
        target.seek(config_offset)
        target.write(rewritten)

        target.seek(selector_start * 512)
        boot = bytearray(target.read(512))
        manifest_start = selector.rescue_manifest_offset
        digest_start = manifest_start + 32
        boot[digest_start:digest_start + 32] = hashlib.sha256(
            rewritten
        ).digest()
        struct.pack_into(
            "<I",
            boot,
            manifest_start + 188,
            zlib.crc32(boot[manifest_start:manifest_start + 188])
                & 0xFFFF_FFFF,
        )
        target.seek(selector_start * 512)
        target.write(boot)


def rewrite_as_legacy_v1(image: Path) -> None:
    with image.open("r+b") as target:
        mbr = bytearray(target.read(512))
        slot_a = bytearray(mbr[462:478])
        data = bytes(mbr[494:510])
        slot_a[0] = 0x80
        mbr[446:510] = bytes(64)
        mbr[446:462] = slot_a
        mbr[462:478] = data
        target.seek(0)
        target.write(mbr)


def set_selector_default_b(image: Path) -> None:
    with image.open("r+b") as target:
        mbr = target.read(512)
        selector_start, _ = struct.unpack_from("<II", mbr, 454)
        policy = (
            b"[all]\ntryboot_a_b=1\nboot_partition=3\n"
            b"[tryboot]\nboot_partition=2\n"
        )
        target.seek((selector_start + 15) * 512)
        target.write(policy.ljust(512, b"\0"))


def set_selector_commit_pending(image: Path) -> None:
    with image.open("r+b") as target:
        mbr = target.read(512)
        data_start, _ = struct.unpack_from("<II", mbr, 502)
        for replica in (0, 1):
            offset = (data_start + replica) * 512 + 64
            target.seek(offset)
            record = bytearray(target.read(160))
            require(len(record) == 160, "boot-control fixture is truncated")
            require(record[25] == 1, "boot-control fixture does not confirm A")
            record[24] = 4
            record[26] = 2
            record[27] = 1
            confirmed_generation = struct.unpack_from("<Q", record, 32)[0]
            struct.pack_into("<Q", record, 40, confirmed_generation + 1)
            struct.pack_into("<Q", record, 48, 0x5357_4946_544F_5301)
            slot_block_count = struct.unpack_from("<Q", record, 64)[0]
            struct.pack_into("<Q", record, 56, slot_block_count)
            record[104:136] = record[72:104]
            struct.pack_into(
                "<I",
                record,
                156,
                zlib.crc32(record[:156]) & 0xFFFF_FFFF,
            )
            target.seek(offset)
            target.write(record)


def set_slot_hidden_sectors(
    image: Path,
    boot_start: int,
    boot_sector: int,
    hidden_sectors: int,
) -> None:
    with image.open("r+b") as target:
        target.seek((boot_start + boot_sector) * 512 + 28)
        target.write(struct.pack("<I", hidden_sectors))


def exhaust_user_data_extent(image: Path) -> None:
    with image.open("r+b") as target:
        mbr = target.read(512)
        data_start, data_count = struct.unpack_from("<II", mbr, 502)
        log_blocks = data_count - 2
        require(
            2 <= log_blocks <= media.MAX_LOG_BLOCKS
                and log_blocks * 512 <= media.MAX_LOG_BYTES,
            "empty-user-data fixture exceeds the bounded log arena",
        )
        for replica in (0, 1):
            offset = (data_start + replica) * 512
            target.seek(offset)
            block = bytearray(target.read(512))
            require(len(block) == 512, "data superblock fixture is truncated")
            struct.pack_into("<Q", block, 32, log_blocks)
            struct.pack_into("<Q", block, 40, data_count)
            struct.pack_into("<Q", block, 48, 0)
            struct.pack_into(
                "<I",
                block,
                60,
                zlib.crc32(block[:60]) & 0xFFFF_FFFF,
            )
            target.seek(offset)
            target.write(block)


def main() -> int:
    with tempfile.TemporaryDirectory(
        prefix="swiftos-rpi5-boot-verifier-"
    ) as temporary:
        root = Path(temporary)
        package = package_fixture(root)
        pristine = root / "pristine.img"
        build(package, pristine)
        boot_start, boot_count = boot_extent(pristine)

        report = verify(
            pristine,
            expected_manifest=package / "SHA256SUMS",
        )
        manifest_entries = (package / "SHA256SUMS").read_text().splitlines()
        require(report["required_file_count"] == len(manifest_entries),
                "verifier did not cover every manifest-listed file")
        require(report["manifest"]["matched_expected_copy"],
                "trusted manifest equality was not reported")
        require(report["unrelated_entries"] == "not-traversed",
                "unrelated-entry policy changed")
        require(report["selected_slots"] == ["A", "B"],
                "whole-media verification did not cover both slots")
        require(
            report["selector_partition"]["type"]
                == media.FAT12_SELECTOR_MBR_TYPE,
            "boot verifier lost the firmware-compatible FAT12 selector MBR type",
        )

        historical_selector = root / "revision-three-fat12-mbr.img"
        shutil.copyfile(pristine, historical_selector)
        set_selector_partition_type(historical_selector, media.FAT12_TYPE)
        historical_report = verify(
            historical_selector,
            expected_manifest=package / "SHA256SUMS",
        )
        require(
            historical_report["selector_partition"]["type"] == media.FAT12_TYPE
                and historical_report["selected_slots"] == ["A", "B"],
            "historical revision-three FAT12 MBR media lost boot verification",
        )
        set_selector_partition_type(historical_selector, 0x0E)
        selector_type_error = verify(historical_selector, should_succeed=False)
        require(
            "SwiftOS A/B MBR layout is invalid" in selector_type_error,
            "boot verifier accepted an unsupported selector MBR type",
        )

        require(
            report["boot_slots"]["A"]["manifest"]["matched_expected_copy"]
            and report["boot_slots"]["B"]["manifest"]["matched_expected_copy"],
            "trusted manifest was not checked against both slots",
        )
        slot_b_start, _ = boot_extent(pristine, "b")
        d0_relative = media.RPI5_BCM2712D0_OVERLAY_PATH
        d0_digest = hashlib.sha256((package / d0_relative).read_bytes()).hexdigest()
        for slot in ("A", "B"):
            require(
                report["boot_slots"][slot]["required_files"]
                    [d0_relative]["sha256"] == d0_digest,
                f"slot {slot} did not verify the pinned BCM2712 D0 overlay",
            )
        require(
            report["boot_slots"]["A"]["fat32"]["hidden_sectors"]
                == boot_start
            and report["boot_slots"]["B"]["fat32"]["hidden_sectors"]
                == slot_b_start,
            "whole-media verifier lost location-specific BPB_HiddSec",
        )

        empty_user_data = root / "empty-user-data.img"
        shutil.copyfile(pristine, empty_user_data)
        exhaust_user_data_extent(empty_user_data)
        error = verify(empty_user_data, should_succeed=False)
        require(
            "both SwiftOS data superblocks are invalid" in error,
            "boot verification accepted a data layout the guest kernel rejects",
        )

        for configuration in ("config.txt", "RESCUE-CONFIG.txt"):
            unsafe_eeprom = root / (
                "eeprom-update-enabled-"
                + configuration.replace(".", "-")
                + ".img"
            )
            shutil.copyfile(pristine, unsafe_eeprom)
            enable_manifested_bootloader_update(
                unsafe_eeprom,
                boot_start,
                configuration,
            )
            enable_manifested_bootloader_update(
                unsafe_eeprom,
                slot_b_start,
                configuration,
            )
            error = verify(unsafe_eeprom, should_succeed=False)
            require(
                "unsafe EEPROM update policy" in error
                    and configuration in error,
                "self-consistent A/B payload enabled an EEPROM update",
            )

        for short_name in (
            b"RECOVERYBIN",
            b"PIEEPROMBIN",
            b"PIEEPROMSIG",
            b"PIEEPROMUPD",
        ):
            unsafe_eeprom_file = root / (
                "unmanifested-eeprom-" + short_name.decode("ascii") + ".img"
            )
            shutil.copyfile(pristine, unsafe_eeprom_file)
            add_unmanifested_root_file(
                unsafe_eeprom_file,
                slot_b_start,
                short_name,
            )
            error = verify(unsafe_eeprom_file, should_succeed=False)
            require(
                "forbidden EEPROM updater" in error,
                "an unmanifested firmware-visible EEPROM updater was accepted",
            )

        unsafe_rescue = root / "selector-rescue-eeprom-update-enabled.img"
        shutil.copyfile(pristine, unsafe_rescue)
        rewrite_selector_rescue_configuration(
            unsafe_rescue,
            original_setting=b"bootloader_update=0",
            replacement_setting=b"bootloader_update=1",
        )
        error = verify(unsafe_rescue, should_succeed=False)
        require(
            "unsafe EEPROM update policy in selector config.txt" in error,
            "self-consistent factory rescue configuration enabled EEPROM updates",
        )

        armed_rescue = root / "selector-rescue-watchdog-enabled.img"
        shutil.copyfile(pristine, armed_rescue)
        rewrite_selector_rescue_configuration(
            armed_rescue,
            original_setting=b"framebuffer_ignore_alpha=1",
            replacement_setting=b"kernel_watchdog_timeout=15",
        )
        error = verify(armed_rescue, should_succeed=False)
        require(
            "unsafe rollback watchdog policy in selector config.txt" in error,
            "self-consistent factory rescue configuration armed a watchdog",
        )

        wrong_selector = root / "selector-journal-disagreement.img"
        shutil.copyfile(pristine, wrong_selector)
        set_selector_default_b(wrong_selector)
        selector_diagnostic = verify(wrong_selector, slot="a")
        require(
            selector_diagnostic["selected_slots"] == ["A"]
                and selector_diagnostic["selector_policy"]
                    ["matches_durable_state"] is False,
            "slot-specific diagnostics rejected a recoverable selector mismatch",
        )
        error = verify(wrong_selector, should_succeed=False)
        require(
            "selector default disagrees with boot-control state" in error,
            "whole-media verification accepted an unconfirmed selector target",
        )
        set_selector_commit_pending(wrong_selector)
        pending_selector = verify(wrong_selector)
        require(
            pending_selector["selector_policy"]["phase"]
                == "selector-commit-pending"
                and pending_selector["selector_policy"]["confirmed_slot"] == "A"
                and pending_selector["selector_policy"]["candidate_slot"] == "B"
                and pending_selector["selector_policy"]["default_slot"] == "B"
                and pending_selector["selector_policy"]
                    ["matches_durable_state"] is True,
            "a valid selector-commit crash snapshot was incorrectly rejected",
        )

        missing_kernel = root / "manifest-without-kernel.img"
        shutil.copyfile(pristine, missing_kernel)
        omit_manifest_entry(missing_kernel, boot_start, "kernel8.img")
        omit_manifest_entry(missing_kernel, slot_b_start, "kernel8.img")
        error = verify(missing_kernel, should_succeed=False)
        require(
            "required Pi 5 boot assets" in error and "kernel8.img" in error,
            "whole-media verification accepted a manifest without its kernel",
        )

        for slot, slot_start in (("A", boot_start), ("B", slot_b_start)):
            missing_d0_overlay = root / f"manifest-without-d0-slot-{slot}.img"
            shutil.copyfile(pristine, missing_d0_overlay)
            omit_manifest_entry(missing_d0_overlay, slot_start, d0_relative)
            if slot == "B":
                known_good_slot = verify(missing_d0_overlay, slot="a")
                require(
                    known_good_slot["selected_slots"] == ["A"],
                    "slot A diagnostics unexpectedly traversed the damaged peer",
                )
            error = verify(missing_d0_overlay, should_succeed=False)
            require(
                "required BCM2712 D0 firmware overlay" in error
                    and d0_relative in error,
                f"slot {slot} accepted a manifest without its D0 overlay",
            )

        missing_rescue_source = root / "manifest-without-rescue-source.img"
        shutil.copyfile(pristine, missing_rescue_source)
        omit_manifest_entry(
            missing_rescue_source,
            boot_start,
            "RESCUE-CONFIG.txt",
        )
        omit_manifest_entry(
            missing_rescue_source,
            slot_b_start,
            "RESCUE-CONFIG.txt",
        )
        error = verify(missing_rescue_source, should_succeed=False)
        require(
            "required A/B release assets" in error
                and "RESCUE-CONFIG.txt" in error,
            "A/B verification accepted a manifest without its rescue source",
        )

        legacy_v1 = root / "legacy-v1-without-rescue-source.img"
        shutil.copyfile(pristine, legacy_v1)
        omit_manifest_entry(legacy_v1, boot_start, "RESCUE-CONFIG.txt")
        rewrite_as_legacy_v1(legacy_v1)
        legacy_report = verify(legacy_v1)
        require(
            legacy_report["selected_slots"] == ["A"]
                and "RESCUE-CONFIG.txt"
                    not in legacy_report["required_files"],
            "legacy v1 verification incorrectly required A/B release assets",
        )

        wrong_hidden = root / "wrong-hidden-sectors.img"
        shutil.copyfile(pristine, wrong_hidden)
        set_slot_hidden_sectors(wrong_hidden, boot_start, 6, slot_b_start)
        error = verify(wrong_hidden, slot="a", should_succeed=False)
        require(
            "boot-sector replicas disagree" in error,
            "A/B verification accepted a mismatched backup BPB_HiddSec",
        )
        set_slot_hidden_sectors(wrong_hidden, boot_start, 0, slot_b_start)
        error = verify(wrong_hidden, slot="a", should_succeed=False)
        require(
            "not the SwiftOS FAT32 format" in error,
            "A/B verification accepted BPB_HiddSec naming its peer slot",
        )

        metadata = root / "host-metadata.img"
        shutil.copyfile(pristine, metadata)
        add_unrelated_host_metadata(metadata, boot_start)
        metadata_report = verify(metadata)
        require(metadata_report["required_file_count"] == len(manifest_entries),
                "host metadata hid a required file")

        strict = run(sys.executable, str(MEDIA_TOOL), "inspect", str(metadata))
        require(strict.returncode != 0 and "invalid cluster" in strict.stdout,
                "strict full-image inspection unexpectedly ignored bad extras")

        partition = root / "boot-partition.img"
        with metadata.open("rb") as source, partition.open("wb") as target:
            source.seek(boot_start * 512)
            shutil.copyfileobj(source, target, length=1_024 * 1_024)
            target.truncate(boot_count * 512)
        partition_report = verify(
            partition,
            partition_image=True,
            slot="a",
        )
        require(partition_report["source"]["layout"] == "fat32-partition-image",
                "partition-image mode was not reported")
        require(partition_report["fat32"]["hidden_sectors"] == boot_start,
                "partition capture lost its physical BPB_HiddSec evidence")

        partition_without_rescue = root / "partition-without-rescue-source.img"
        shutil.copyfile(partition, partition_without_rescue)
        omit_manifest_entry(partition_without_rescue, 0, "RESCUE-CONFIG.txt")
        partition_legacy_report = verify(
            partition_without_rescue,
            partition_image=True,
            slot="a",
        )
        require(
            "RESCUE-CONFIG.txt"
                not in partition_legacy_report["required_files"],
            "partition-only diagnostics incorrectly inferred a trusted A/B layout",
        )

        corrupt = root / "corrupt-required-file.img"
        shutil.copyfile(pristine, corrupt)
        corrupt_kernel(corrupt, boot_start)
        error = verify(corrupt, should_succeed=False)
        require(
            "required-file checksum mismatch: kernel8.img" in error,
            "required-file corruption did not name the failed boot file",
        )

        # A diagnostic may deliberately inspect the known-good slot even when
        # its peer is damaged, while the default whole-media policy must cover
        # and reject either broken slot.
        corrupt_b = root / "corrupt-slot-b.img"
        shutil.copyfile(pristine, corrupt_b)
        slot_b_start, _ = boot_extent(corrupt_b, "b")
        corrupt_kernel(corrupt_b, slot_b_start)
        slot_a_report = verify(corrupt_b, slot="a")
        require(slot_a_report["selected_slots"] == ["A"],
                "slot-specific verification did not remain scoped to A")
        error = verify(corrupt_b, should_succeed=False)
        require(
            "required-file checksum mismatch: kernel8.img" in error,
            "slot B corruption passed whole-media verification",
        )

        corrupt_d0_b = root / "corrupt-d0-slot-b.img"
        shutil.copyfile(pristine, corrupt_d0_b)
        corrupt_d0_overlay(corrupt_d0_b, slot_b_start)
        intact_d0_slot = verify(corrupt_d0_b, slot="a")
        require(
            intact_d0_slot["selected_slots"] == ["A"],
            "slot A diagnostics unexpectedly rejected its intact D0 overlay",
        )
        error = verify(corrupt_d0_b, should_succeed=False)
        require(
            "required-file checksum mismatch: " + d0_relative in error,
            "slot B BCM2712 D0 overlay corruption passed whole-media verification",
        )

        wrong_manifest = root / "wrong-SHA256SUMS"
        wrong_manifest.write_bytes(b"not the trusted manifest\n")
        error = verify(
            pristine,
            expected_manifest=wrong_manifest,
            should_succeed=False,
        )
        require("differs from the expected manifest" in error,
                "trusted manifest mismatch was not rejected")

        legacy = root / "legacy-revision-two.img"
        shutil.copyfile(pristine, legacy)
        set_media_layout_fingerprint(legacy, 0x5357_4142_0000_0002)
        error = verify(legacy, should_succeed=False)
        require(
            "legacy-read-only; whole-card reflash required" in error,
            "boot verifier did not explicitly refuse legacy A/B media",
        )

    print("Raspberry Pi 5 boot partition verifier: 22 groups passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
