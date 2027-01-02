#!/usr/bin/env python3
"""Incremental development build of the kernel's Swift code.

Subsystems compile as separate modules in parallel, and only modules
whose inputs changed are rebuilt. Subsystem modules keep their internal
declarations and are imported with `@testable`, so sources need no access
annotations. The default build remains one whole-program compilation.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import threading
import time

LEAVES = ["SwiftOSNet", "SwiftOSInput", "SwiftOSGraphics", "SwiftOSStorage"]

# name: (included paths, excluded paths, dependencies). Dependencies come first.
MODULES: dict[str, tuple[list[str], list[str], list[str]]] = {
    "SwiftOSNet": (["Kernel/Networking"], [], []),
    "SwiftOSInput": (["Kernel/Input"], [], []),
    "SwiftOSGraphics": (["Kernel/Graphics"], ["Kernel/Graphics/ActiveDisplayBackend.swift"], []),
    "SwiftOSStorage": (
        ["Kernel/Storage", "Kernel/FileSystem", "Kernel/Update/BootSlot.swift",
         "Kernel/Debug/KernelLogRing.swift", "Kernel/Debug/PersistentKernelLogCodec.swift"],
        ["Kernel/FileSystem/EL0FileSystemExceptionDispatcher.swift"], []),
    "SwiftOSUI": (["Kernel/UI"], [], ["SwiftOSInput", "SwiftOSGraphics", "SwiftOSStorage"]),
    "SwiftOSBase": (
        ["Kernel/Arch/AArch64/CPU.swift", "Kernel/Arch/AArch64/LinkerLayout.swift",
         "Kernel/Core/PhysicalBytes.swift", "Kernel/Memory", "Kernel/Platform",
         "Kernel/Interrupts", "Kernel/SMP", "Kernel/Scheduler",
         "Kernel/Monitor/MonitorCommand.swift",
         "Kernel/FileSystem/EL0FileSystemExceptionDispatcher.swift",
         "Kernel/Drivers/BootDriverResources.swift", "Kernel/Drivers/MMIO.swift",
         "Kernel/Drivers/FirmwarePropertyMailbox.swift",
         "Kernel/Drivers/PL011TransmitPollingPolicy.swift",
         "Kernel/Drivers/RaspberryPiFirmwareMailboxScratch.swift",
         "Kernel/Drivers/SimpleFramebufferDisplay.swift",
         "Kernel/Update/BootUpdateRuntimeBootContext.swift",
         "Kernel/Update/KernelUpdateActivation.swift",
         "Kernel/Update/RaspberryPiBootObservation.swift",
         "Kernel/Update/RaspberryPiTryBootFirmware.swift"],
        ["Kernel/Memory/KernelMemoryRuntime.swift", "Kernel/SMP/KernelSMP.swift",
         "Kernel/SMP/SecondaryProcessor.swift", "Kernel/SMP/SecondaryProcessorWorkRuntime.swift",
         "Kernel/Scheduler/KernelEL0Runtime.swift"],
        LEAVES),
    "SwiftOSVirtIO": (
        ["Kernel/Drivers/VirtIO"],
        ["Kernel/Drivers/VirtIO/QEMUAcceleratedFileManagerRuntime.swift",
         "Kernel/Drivers/VirtIO/QEMUVirtIOInputRuntime.swift",
         "Kernel/Drivers/VirtIO/QEMUVirtIONetworkRuntime.swift"],
        ["SwiftOSBase", "SwiftOSUI"]),
    "SwiftOSDrivers": (
        ["Kernel/Drivers/Network", "Kernel/Drivers/Storage", "Kernel/Drivers/USB",
         "Kernel/Drivers/Watchdog/BCM2712PMWatchdog.swift", "Kernel/Update",
         "Kernel/Debug/BootIdentity.swift", "Kernel/Debug/DebugStatusSnapshot.swift",
         "Kernel/Debug/SDBGProtocol.swift", "Kernel/Debug/SDBGService.swift",
         "Kernel/Debug/SDBGStreamDecoder.swift", "Kernel/Debug/SDBGTransportSession.swift",
         "Kernel/Debug/SDBGTypedPayload.swift"],
        ["Kernel/Drivers/Network/RP1GEMNetworkRuntime.swift",
         "Kernel/Drivers/Storage/QEMUEL0FileSystemRuntime.swift",
         "Kernel/Drivers/Storage/QEMUSwiftFSRuntime.swift",
         "Kernel/Drivers/Storage/RaspberryPi5StorageRuntime.swift",
         "Kernel/Drivers/USB/DWC2MMIORegisterAccess.swift",
         "Kernel/Drivers/USB/DWC2USBDebugGadget.swift",
         "Kernel/Drivers/USB/DWC2USBDebugGadgetMMIO.swift",
         "Kernel/Update/RaspberryPiKernelUpdateActivator.swift"],
        ["SwiftOSBase"]),
}
ROOT_MODULE = "SwiftOSKernel"


def expand(paths: list[str]) -> set[str]:
    found: set[str] = set()
    for p in paths:
        path = Path(p)
        found |= {str(f) for f in path.rglob("*.swift")} if path.is_dir() else {p}
    return found


def partition() -> dict[str, list[str]]:
    remaining = expand(["Kernel"])
    result = {}
    for name, (include, exclude, _) in MODULES.items():
        files = (expand(include) - set(exclude)) & remaining
        result[name] = sorted(files)
        remaining -= files
    result[ROOT_MODULE] = sorted(remaining)
    return result


def closure(name: str) -> list[str]:
    deps = list(MODULES) if name == ROOT_MODULE else MODULES[name][2]
    seen: list[str] = []
    for dep in deps:
        for d in [*closure(dep), dep]:
            if d not in seen:
                seen.append(d)
    return seen


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--swiftc", default="swiftc")
    parser.add_argument("--flags", required=True)
    parser.add_argument("--include", required=True)
    parser.add_argument("--external", nargs="*", default=[], help="prebuilt module objects")
    parser.add_argument("--dir", required=True, type=Path)
    parser.add_argument("-o", "--output", required=True, type=Path,
                        help="file that receives the list of objects to link")
    parser.add_argument("-j", "--jobs", type=int, default=os.cpu_count() or 4)
    args = parser.parse_args()

    swiftc = shlex.split(args.swiftc)
    flags = shlex.split(args.flags)
    version = subprocess.run([*swiftc, "--version"], capture_output=True, text=True, check=True).stdout
    args.dir.mkdir(parents=True, exist_ok=True)
    files = partition()

    base = hashlib.sha256(json.dumps([version, flags, args.jobs]).encode())
    for ext in args.external:
        base.update(Path(ext).read_bytes())
        # Generic code is only in the module interface beside the object.
        interface = Path(ext).with_suffix(".swiftmodule")
        if interface.is_file():
            base.update(interface.read_bytes())
    keys: dict[str, str] = {}
    for name in [*MODULES, ROOT_MODULE]:
        h = base.copy()
        h.update(name.encode())
        for dep in closure(name):
            h.update(keys[dep].encode())
        for f in files[name]:
            h.update(f.encode() + b"\0" + Path(f).read_bytes())
        keys[name] = h.hexdigest()

    def build(name: str) -> list[str]:
        obj, stamp = args.dir / f"{name}.o", args.dir / f"{name}.json"
        if stamp.exists():
            saved = json.loads(stamp.read_text())
            if saved["key"] == keys[name] and all(Path(o).exists() for o in saved["objects"]):
                return saved["objects"]
        stamp.unlink(missing_ok=True)
        cmd = [*swiftc, *flags, "-module-name", name, "-I", args.include, "-I", str(args.dir)]
        for dep in closure(name):
            cmd += ["-Xfrontend", "-testable-import-module", "-Xfrontend", dep]
        start = time.monotonic()
        if name == ROOT_MODULE and args.jobs > 1:
            parts = args.dir / "parts"
            shutil.rmtree(parts, ignore_errors=True)
            parts.mkdir()
            mapping = {f: {"object": str(parts / f"{i}.o")} for i, f in enumerate(files[name])}
            (parts / "map.json").write_text(json.dumps(mapping))
            cmd += ["-num-threads", str(args.jobs), "-c", "-output-file-map", str(parts / "map.json")]
            subprocess.run([*cmd, *files[name]], check=True)
            objects = sorted(str(p) for p in parts.glob("*.o"))
        else:
            if name != ROOT_MODULE:
                cmd += ["-enable-testing", "-emit-module",
                        "-emit-module-path", str(args.dir / f"{name}.swiftmodule")]
            subprocess.run([*cmd, "-emit-object", *files[name], "-o", str(obj)], check=True)
            objects = [str(obj)]
        stamp.write_text(json.dumps({"key": keys[name], "objects": objects}))
        print(f"built {name} ({len(files[name])} files) in {time.monotonic() - start:.1f}s", flush=True)
        return objects

    try:
        # One thread per module, so waiting on a dependency cannot deadlock.
        limit = threading.Semaphore(max(1, args.jobs))
        futures = {}
        submitted = threading.Event()

        def task(name: str) -> list[str]:
            submitted.wait()
            for dep in MODULES[name][2]:
                futures[dep].result()
            with limit:
                return build(name)

        with ThreadPoolExecutor(max_workers=len(MODULES)) as pool:
            for name in MODULES:
                futures[name] = pool.submit(task, name)
            submitted.set()
            objects = [o for future in futures.values() for o in future.result()]
        objects += build(ROOT_MODULE)
    except subprocess.CalledProcessError as error:
        return error.returncode or 1

    # Objects are linked directly: a partial link would defeat --gc-sections.
    args.output.write_text("\n".join(objects) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
