#!/usr/bin/env python3
"""Prepare a USB drive that captures hardware data when a machine boots from
it, then bring the results back and decode them.

    swiftos_capture.py prepare [DRIVE]   copy the boot probe and collectors
    swiftos_capture.py prepare --live    also boot a small Linux for live data,
                                         with a boot menu and a USB-C link
    swiftos_capture.py collect [DRIVE]   copy captures off the drive and decode
    swiftos_capture.py decode DIR        decode one capture directory
    swiftos_capture.py list              show candidate drives

DRIVE is the mount point of a FAT-formatted drive. Files are only copied;
the drive is never erased or repartitioned.
"""
from __future__ import annotations

import argparse
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import shutil
import subprocess
import sys
import zipfile

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[1]
HERE = ROOT / "tools" / "capture"
sys.path.insert(0, str(HERE))
import bootcfg  # noqa: E402
import decode  # noqa: E402
import live  # noqa: E402

PROBE = ROOT / ".build" / "uefi" / "probe.efi"
INVENTORY = ROOT / ".build" / "swiftos-inventory"
HELPER = ROOT / ".build" / "live" / "hwprobe"
LINKD = ROOT / ".build" / "live" / "linkd"
CACHE = ROOT / ".build" / "live" / "cache"
MARKER = "CAPTURE.ID"
RUN = re.compile(r"^(RUN|WIN|LINUX|LINK)\d{3}$", re.I)
FAT = {"vfat", "msdos"}

LAUNCHER = """@echo off
rem Runs the SwiftOS hardware collector and saves the results on this drive.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0SWIFTOS\\collect-windows.ps1" %*
pause
"""

README = """SwiftOS hardware capture drive
==============================

1. Before booting from this drive, save your BitLocker recovery key.
2. Turn off Secure Boot in the firmware setup, then pick this drive from the
   one-time boot menu (often F12 or Fn+F12 on Lenovo).
3. The probe saves what it finds to SWIFTOS\\RUNnnn and waits for a key.
   Press S to shut down. Each boot gets a new folder.

If this drive was prepared with --live, a small Linux system starts next,
records live pin, clock, and power state into SWIFTOS\\LINUXnnn, copies
firmware from unencrypted internal disks, and powers off.

If a boot menu appears, the marked entry starts after a few seconds.
Press L there for the USB link, then connect another computer over USB-C
and run on it:  python3 tools/swiftos_link.py info
That session leaves its log in SWIFTOS\\LINKnnn.

Firmware for Wi-Fi, audio, and the battery lives inside Windows, which the
boot probe cannot read. To copy it, start Windows and double-click
COLLECT-WINDOWS.cmd on this drive. Results go to SWIFTOS\\WINnnn.

On Linux, run:  sudo sh SWIFTOS/collect-linux.sh
This also records live GPIO pin state, clocks, and regulators.

Back on your development machine, run:
    python3 tools/swiftos_capture.py collect
"""


class Fail(Exception):
    pass


def run(*cmd):
    return subprocess.run(cmd, check=True, capture_output=True).stdout


# ------------------------------------------------------------------ drives

def mac_drives():
    found = []
    listing = plistlib.loads(run("diskutil", "list", "-plist", "external", "physical"))
    for disk in listing.get("AllDisksAndPartitions", []):
        for part in [disk, *disk.get("Partitions", [])]:
            if not part.get("MountPoint"):
                continue
            info = plistlib.loads(run("diskutil", "info", "-plist", part["DeviceIdentifier"]))
            if info.get("Internal"):
                continue
            found.append({"path": part["MountPoint"], "label": info.get("VolumeName", ""),
                          "fs": info.get("FilesystemType", ""), "size": info.get("TotalSize", 0),
                          "device": part["DeviceIdentifier"]})
    return found


def linux_drives(tree=None):
    if tree is None:
        tree = json.loads(run("lsblk", "-J", "-b", "-o", "NAME,PATH,FSTYPE,LABEL,SIZE,RM,TRAN,MOUNTPOINT,TYPE"))
    found = []

    def walk(node, external):
        external = external or node.get("rm") in (True, 1, "1") or node.get("tran") == "usb"
        mount = node.get("mountpoint")
        if external and mount and mount not in ("/", "/boot", "/boot/efi", "/efi"):
            found.append({"path": mount, "label": node.get("label") or "", "fs": node.get("fstype") or "",
                          "size": int(node.get("size") or 0), "device": node.get("path") or node["name"]})
        for child in node.get("children", []):
            walk(child, external)

    for node in tree.get("blockdevices", []):
        walk(node, False)
    return found


def windows_drives():
    script = ("Get-Volume | Where-Object { $_.DriveType -eq 'Removable' -and $_.DriveLetter } | "
              "Select-Object DriveLetter,FileSystemLabel,FileSystem,Size | ConvertTo-Json")
    raw = run("powershell", "-NoProfile", "-Command", script).decode().strip()
    items = json.loads(raw) if raw else []
    return [{"path": f"{v['DriveLetter']}:\\", "label": v.get("FileSystemLabel") or "", "fs": v.get("FileSystem") or "",
             "size": v.get("Size") or 0, "device": f"{v['DriveLetter']}:"}
            for v in (items if isinstance(items, list) else [items])]


def drives():
    try:
        if sys.platform == "darwin":
            return mac_drives()
        if os.name == "nt":
            return windows_drives()
        return linux_drives()
    except (OSError, subprocess.CalledProcessError, ValueError, plistlib.InvalidFileException):
        return []


def is_fat(fs):
    fs = fs.lower()
    return fs in FAT or fs.startswith("fat")


def child(folder: Path, name: str) -> Path:
    """Case-insensitive lookup, since FAT names vary by host."""
    if folder.is_dir():
        for p in folder.iterdir():
            if p.name.lower() == name.lower():
                return p
    return folder / name


def runs(drive: Path):
    base = child(drive, "SWIFTOS")
    return sorted(p for p in base.iterdir() if p.is_dir() and RUN.match(p.name)) if base.is_dir() else []


def describe(d):
    return f"{d['path']}  ({d['label'] or 'no label'}, {d['fs'] or '?'}, {d['size'] / 1e9:.1f} GB, {d['device']})"


def choose(arg, need_capture=False):
    if arg:
        path = Path(arg).expanduser().resolve()
        if not path.is_dir():
            raise Fail(f"{arg} is not a mounted directory")
        system = path == Path(os.environ.get("SystemDrive", "C:") + "\\") if os.name == "nt" else path == Path("/")
        if system or path == Path.home() or path in (ROOT, *ROOT.parents):
            raise Fail(f"refusing to use {path}; give the mount point of a USB drive")
        return path
    found = drives()
    if need_capture:
        found = [d for d in found if runs(Path(d["path"]))]
    else:
        found = [d for d in found if is_fat(d["fs"])] or found
    if len(found) == 1:
        return Path(found[0]["path"])
    if not found:
        raise Fail("no USB drive with captures found; pass its mount point" if need_capture
                   else "no mounted USB drive found; plug one in or pass its mount point")
    raise Fail("several drives found; pass one of:\n  " + "\n  ".join(map(describe, found)))


def filesystem(path: Path):
    for d in drives():
        if Path(d["path"]).resolve() == path.resolve():
            return d
    return None


# ----------------------------------------------------------------- prepare

def build(target, output, skip):
    if not skip and shutil.which("make"):
        print(f"building {target}...")
        r = subprocess.run(["make", "-s", target], cwd=ROOT, capture_output=True, text=True)
        if r.returncode:
            raise Fail(f"make {target} failed:\n{r.stdout[-2000:]}{r.stderr[-2000:]}")
    return output if output.exists() else None


def put(src_bytes: bytes, dest: Path):
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_name(dest.name + ".tmp")
    with open(tmp, "wb") as f:
        f.write(src_bytes)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, dest)
    if hashlib.sha256(dest.read_bytes()).digest() != hashlib.sha256(src_bytes).digest():
        raise Fail(f"verification failed for {dest}")


def flag(base: Path, name: str, on: bool):
    p = child(base, name)
    if on:
        put(b"", p)
    elif p.exists():
        p.unlink()


def prepare(args):
    if not args.live and (args.board or args.display or args.i2c_scan or args.kernel_args or args.kernel_deb
                          or args.link or args.link_wait is not None or args.default == "link"):
        args.live = True
    link = args.live and args.link is not False
    if args.default == "link" and not link:
        raise Fail("--default link needs the USB link")
    link_settings = bootcfg.parse_settings(args.link_cfg)
    if args.link_wait is not None:
        link_settings["wait"] = str(args.link_wait)
    for k, v in link_settings.items():
        if not re.fullmatch(bootcfg.LINK_KEYS.get(k, r"(?!)"), v):
            raise Fail(f"invalid link setting {k}={v}; known: {', '.join(bootcfg.LINK_KEYS)}")
    custom = bootcfg.Payload.from_args(args.payload, args) if args.payload else None
    drive = choose(args.drive)
    info = filesystem(drive)
    if info:
        print(f"using {describe(info)}")
        if not is_fat(info["fs"]):
            raise Fail(f"{drive} is {info['fs'] or 'not FAT'}. UEFI boots from FAT32. Back up the drive and "
                       "reformat it as FAT32 (on macOS: Disk Utility, Erase, MS-DOS (FAT), Master Boot Record).")
        if info["label"].upper().startswith("SWIFTOS-"):
            raise Fail(f"{drive} looks like SwiftOS boot media; use a separate drive")
    elif not args.force:
        raise Fail(f"{drive} is not a recognized removable drive. Pass --force to copy there anyway.")
    if child(drive, "kernel8.img").exists() or child(drive, "autoboot.txt").exists():
        raise Fail(f"{drive} looks like Raspberry Pi boot media; use a separate drive")

    base = child(drive, "SWIFTOS")
    loader = child(child(child(drive, "EFI"), "BOOT"), "BOOTAA64.EFI")
    ours = child(base, MARKER).exists()
    if loader.exists() and not ours and not args.replace_loader:
        raise Fail(f"{loader} already exists and was not installed by this tool. "
                   "Pass --replace-loader to keep it as BOOTAA64.BAK and replace it.")
    if shutil.disk_usage(drive).free < 16 << 20:
        raise Fail(f"{drive} needs at least 16 MiB free")

    dtb = None
    if args.dtb:
        dtb = Path(args.dtb).read_bytes()
        if dtb[:4] != b"\xd0\x0d\xfe\xed":
            raise Fail(f"{args.dtb} is not a compiled device tree")
    probe = Path(args.probe) if args.probe else build("uefi-probe", PROBE, args.no_build)
    if not probe or not probe.exists():
        raise Fail("the UEFI probe is not built; run `make uefi-probe` or pass --probe FILE")
    image = probe.read_bytes()
    if image[:2] != b"MZ":
        raise Fail(f"{probe} is not an EFI application")

    if not args.yes and sys.stdin.isatty():
        if input(f"Copy the capture tools to {drive}? Existing files stay. [y/N] ").strip().lower() != "y":
            raise Fail("cancelled")

    payload = None
    if args.live:
        helper = build("live-helper", HELPER, args.no_build)
        if link and not LINKD.exists():
            if args.link:
                raise Fail("the link daemon is not built; run `make live-helper`")
            print("warning: the link daemon is not built, so the USB link is left out", file=sys.stderr)
            link = False
        try:
            payload = live.build(CACHE, helper, secrets.token_hex(8), board=args.board,
                                 dtb=Path(args.dtb) if args.dtb else None, display=args.display,
                                 extra=args.kernel_args, options=["i2cscan"] if args.i2c_scan else (),
                                 packages=args.kernel_deb, linkd=LINKD if link else None)
        except live.LiveError as e:
            raise Fail(str(e)) from e
        need = sum(map(len, payload.values())) + (32 << 20)
        if shutil.disk_usage(drive).free < need:
            raise Fail(f"{drive} needs {need >> 20} MiB free for the live system")

    boot = child(base, "BOOT")
    menu = link or args.menu or args.serial_link or custom is not None or args.default or child(boot, "MENU.CFG").exists()
    previous = None
    if loader.exists() and not ours:
        backup = loader.with_name("BOOTAA64.BAK")
        n = 1
        while backup.exists() and backup.read_bytes() != loader.read_bytes():
            n += 1
            backup = loader.with_name(f"BOOTAA64.{n}.BAK")
        if menu:
            try:
                previous = bootcfg.Payload(loader.read_bytes(), "Previous boot loader")
            except bootcfg.ConfigError:
                pass
        os.replace(loader, backup)
    put(image, loader)
    put(f"swiftos-capture {hashlib.sha256(image).hexdigest()}\n".encode(), child(base, MARKER))
    for name in ("collect-linux.sh", "collect-windows.ps1"):
        put((HERE / name).read_bytes(), child(base, name))
    put(LAUNCHER.replace("\n", "\r\n").encode(), child(drive, "COLLECT-WINDOWS.cmd"))
    put(README.replace("\n", "\r\n").encode(), child(drive, "SWIFTOS-README.txt"))
    if dtb:
        put(dtb, child(base, "BOARD.DTB"))
    target = child(base, "LIVE")
    if target.exists():
        shutil.rmtree(target)
    if payload:
        for name, blob in payload.items():
            put(blob, target / name)
    flag(base, "NOFW", args.no_firmware)
    flag(base, "POWEROFF", args.poweroff)
    flag(base, "BASIC", args.basic)
    if menu:
        setup_boot(args, boot, link, link_settings, custom, previous)

    print(f"\n{drive} is ready. Eject it and boot the target machine from it.")
    if payload:
        print("After the firmware capture, Linux starts, records live data, and powers the machine off.")
        if link:
            print("Connect a USB-C cable to this computer during the wait that follows, or press L in the boot menu,")
            print("then run: python3 tools/swiftos_link.py info")
    else:
        print("Add --live to also record live pin and power state in the same boot.")
    print("Save the BitLocker recovery key first and turn off Secure Boot.")
    print("Afterwards, plug the drive back in and run: python3 tools/swiftos_capture.py collect")
    if shutil.disk_usage(drive).free < 1 << 30 and not args.no_firmware:
        print("Note: less than 1 GiB is free, which may not hold all firmware files.")


def setup_boot(args, boot, link, link_settings, custom, previous):
    boot.mkdir(parents=True, exist_ok=True)
    default = args.default
    if not default and not child(boot, "MENU.CFG").exists():
        default = "capture" if args.live else "probe"
    bootcfg.write_menu(boot, default, args.menu_timeout, True if args.serial_link else None)
    if link or args.serial_link:
        bootcfg.pair(boot)
        bootcfg.write_link_config(boot, link_settings)
    elif args.live:
        child(boot, "LINK.KEY").unlink(missing_ok=True)
    state = bootcfg.read_state(boot)
    if previous:
        slot = bootcfg.install(boot, previous)
        print(f"kept the previous boot loader in slot {slot}")
    if custom:
        slot = bootcfg.install(boot, custom, args.slot)
        state = bootcfg.read_state(boot)
        # Installed by hand from this computer, so it counts as confirmed.
        state["active"] = slot
        bootcfg.write_state(boot, state)
        print(f"installed {custom.settings['name']} ({custom.kind}) in slot {slot}")


# ----------------------------------------------------------------- collect

def inventory_tool(skip):
    try:
        return build("inventory", INVENTORY, skip)
    except Fail as e:
        print(f"warning: skipping inventory ({str(e).splitlines()[0]})", file=sys.stderr)
        return None


def report(folder, result):
    bits = [f"{result[k]} {k}" for k in ("devices", "pins", "buses", "pci", "firmware") if result[k]]
    note = f" (stopped during {result['status']})" if result["status"] not in ("", "complete") else ""
    print(f"{folder.name}: {', '.join(bits) or 'nothing decoded'}{note}")
    print(f"  {folder / 'decoded' / 'SUMMARY.md'}")


def copy_tree(src: Path, dest: Path):
    for p in src.rglob("*"):
        if p.is_symlink() or p.name.startswith("._"):
            continue
        target = dest / p.relative_to(src)
        if p.is_dir():
            target.mkdir(parents=True, exist_ok=True)
        elif p.is_file():
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(p, target)


def collect(args):
    drive = choose(args.drive, need_capture=True)
    found = runs(drive)
    if not found:
        raise Fail(f"no captures in {child(drive, 'SWIFTOS')}. Did the machine boot from this drive?")
    dest = Path(args.out) if args.out else Path.cwd() / f"capture-{datetime.now():%Y%m%d-%H%M%S}"
    if dest.exists() and any(dest.iterdir()):
        raise Fail(f"{dest} is not empty")
    dest.mkdir(parents=True, exist_ok=True)
    board = child(child(drive, "SWIFTOS"), "BOARD.DTB")
    dtb = Path(args.dtb) if args.dtb else (board if board.exists() else None)
    inv = inventory_tool(args.no_build)
    for r in found:
        target = dest / r.name.upper()
        target.mkdir()
        copy_tree(r, target)
        report(target, decode.decode(target, inv, dtb))

    # The shareable archive leaves out vendor firmware.
    archive = dest / "capture-share.zip"
    with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as z:
        for p in sorted(dest.rglob("*")):
            rel = p.relative_to(dest)
            if not p.is_file() or p == archive:
                continue
            if any(part.lower() == "firmware" for part in rel.parts) or re.fullmatch(r"FW\d+\.BIN", p.name, re.I):
                continue
            z.write(p, rel.as_posix())
    print(f"\nCaptures are in {dest}\nShareable archive without firmware binaries: {archive}")


def decode_cmd(args):
    folder = Path(args.dir)
    if not folder.is_dir():
        raise Fail(f"{folder} is not a directory")
    report(folder, decode.decode(folder, inventory_tool(args.no_build), Path(args.dtb) if args.dtb else None))


def list_cmd(_):
    found = drives()
    for d in found:
        n = len(runs(Path(d["path"])))
        print(describe(d) + (f"  {n} capture(s)" if n else "") + ("" if is_fat(d["fs"]) else "  needs FAT32"))
    if not found:
        print("no mounted USB drives found")


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("prepare", help="copy the boot probe and collectors to a drive")
    p.add_argument("drive", nargs="?")
    p.add_argument("--dtb", help="board device tree to carry along and compare against")
    g = p.add_argument_group("live capture")
    g.add_argument("--live", action="store_true",
                   help="boot a minimal Linux after the probe to record live state (downloads about 340 MB once)")
    g.add_argument("--board", help="device tree name to use, or 'acpi' for none; default detects the board")
    g.add_argument("--display", action="store_true", help="also load the native display driver to read EDID")
    g.add_argument("--i2c-scan", action="store_true", help="probe every I2C address for devices")
    g.add_argument("--kernel-args", default="", metavar="ARGS", help="extra kernel arguments")
    g.add_argument("--kernel-deb", nargs="+", metavar="DEB", help="use these kernel packages instead of downloading")
    g = p.add_argument_group("boot menu and USB link")
    g.add_argument("--link", action=argparse.BooleanOptionalAction, default=None,
                   help="serve the USB-C link from the live system (default with --live)")
    g.add_argument("--link-wait", type=int, metavar="SECONDS", help="how long to wait for a connection after capture")
    g.add_argument("--link-cfg", action="append", metavar="KEY=VALUE", help="link setting, such as role=device")
    g.add_argument("--menu", action="store_true", help="show the boot menu even without --live")
    g.add_argument("--default", choices=bootcfg.DEFAULTS, help="entry the boot menu starts")
    g.add_argument("--menu-timeout", type=int, metavar="SECONDS")
    g.add_argument("--serial-link", action="store_true", help="also serve the link on the firmware serial port")
    g.add_argument("--slot", choices=("a", "b"), help="slot for --payload")
    bootcfg.add_payload_args(p, "payload-")
    p.add_argument("--no-firmware", action="store_true", help="do not copy firmware binaries")
    p.add_argument("--poweroff", action="store_true", help="power off automatically when done")
    p.add_argument("--basic", action="store_true", help="save only the summary and ACPI tables")
    p.add_argument("--probe", help="use a prebuilt EFI probe")
    p.add_argument("--replace-loader", action="store_true", help="back up and replace a foreign boot loader; the boot menu keeps it in a slot")
    p.add_argument("--force", action="store_true", help="allow a directory that is not a removable drive")
    p.add_argument("-y", "--yes", action="store_true")
    p.set_defaults(fn=prepare)
    c = sub.add_parser("collect", help="copy captures off a drive and decode them")
    c.add_argument("drive", nargs="?")
    c.add_argument("-o", "--out")
    c.add_argument("--dtb")
    c.set_defaults(fn=collect)
    d = sub.add_parser("decode", help="decode one capture directory in place")
    d.add_argument("dir")
    d.add_argument("--dtb")
    d.set_defaults(fn=decode_cmd)
    for s in (p, c, d):
        s.add_argument("--no-build", action="store_true", help="use existing build outputs")
    sub.add_parser("list", help="show candidate drives").set_defaults(fn=list_cmd)
    args = ap.parse_args(argv)
    try:
        args.fn(args)
    except (Fail, OSError, bootcfg.ConfigError) as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
