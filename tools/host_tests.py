#!/usr/bin/env python3
"""Run the Makefile's host tests in parallel with a content-addressed cache.

The Makefile stays the single source of truth: this tool reads the commands
`make -n` would run. A compiled test is reused while its compiler, flags, and
source contents are unchanged, and a passing result is reused for the same
inputs. Commands it does not recognize always run.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
import hashlib
import json
import os
from pathlib import Path
import platform
import shlex
import subprocess
import sys
import threading
import time

ROOT = Path(__file__).resolve().parents[1]

# Ordered: the first matching rule names a test's group.
GROUPS = [
    ("modules", ("Modules/", "Tests/Modules/")),
    ("tools", ("tools/",)),
    ("update", ("Kernel/Update/", "Tests/Host/rpi5")),
    ("usb", ("Kernel/Drivers/USB/",)),
    ("filesystem", ("Kernel/FileSystem/SwiftFS",)),
    ("storage", ("Kernel/Storage/SwiftOSDataVolume", "Kernel/Storage/DeferredPersistentLog")),
    ("debug", ("Kernel/Debug/",)),
    ("network", ("Kernel/Networking/", "Kernel/Drivers/Network/",
                 "Kernel/Drivers/VirtIO/VirtIONetwork", "Kernel/Platform/PlatformNetwork")),
    ("ui", ("Kernel/UI/",)),
    ("filesystem", ("Kernel/FileSystem/",)),
    ("storage", ("Kernel/Storage/", "Kernel/Drivers/Storage/",
                 "Kernel/Drivers/VirtIO/VirtIOBlock")),
    ("input", ("Kernel/Input/",)),
    ("graphics", ("Kernel/Drivers/VirtIO/VirGL", "Kernel/Drivers/VirtIO/VirtIOGPU",
                  "Kernel/Graphics/GPU/",
                  "Kernel/Graphics/Runtime/")),
    ("memory", ("Kernel/Memory/", "Kernel/Runtime/")),
    ("platform", ("Kernel/Platform/",)),
    ("graphics", ("Kernel/Graphics/",)),
    ("kernel", ("Kernel/",)),
]
# Shared by many unrelated tests, so they never decide a group.
COMMON = ("Kernel/Graphics/DisplayMode.swift", "Kernel/Graphics/DisplayMemory.swift",
          "Kernel/Memory/PhysicalMemory.swift", "Kernel/Core/PhysicalBytes.swift",
          "Kernel/Storage/StorageCRC32.swift")


@dataclass
class Job:
    name: str
    compile: list[str] | None = None
    run: str = ""
    sources: list[str] = field(default_factory=list)
    inputs: list[str] = field(default_factory=list)
    output: str = ""
    group: str = "other"
    key: str = ""


def classify(paths: list[str]) -> str:
    specific = [p for p in paths if p not in COMMON] or paths
    for group, prefixes in GROUPS:
        if any(p.startswith(prefixes) for p in specific):
            return group
    return "other"


def logical_lines(text: str) -> list[str]:
    return [line.strip() for line in text.replace("\\\n", " ").splitlines() if line.strip()]


def discover(make: list[str], target: str, build_dir: str) -> list[Job]:
    listing = subprocess.run([*make, "-n", "--no-print-directory", target],
                             cwd=ROOT, check=True, text=True, capture_output=True).stdout
    jobs: list[Job] = []
    pending: Job | None = None
    for line in logical_lines(listing):
        if pending is not None:
            if line == pending.output:
                pending.run = line
                jobs.append(pending)
                pending = None
                continue
            jobs.append(Job(pending.name, run=shlex.join(pending.compile or []), sources=pending.sources))
            pending = None
        try:
            argv = shlex.split(line)
        except ValueError:
            argv = []
        if argv[:2] == ["mkdir", "-p"]:
            (ROOT / argv[2]).mkdir(parents=True, exist_ok=True)
            continue
        if argv[-1:] == ["--version"]:
            continue
        if "-o" in argv and "-parse-as-library" in argv and "-emit-library" not in argv:
            output = argv[argv.index("-o") + 1]
            if output.startswith(build_dir + "/"):
                sources = [a for a in argv if a.endswith(".swift")]
                libs = [a for a in argv if a.endswith(".a")]
                pending = Job(Path(output).name, compile=argv, sources=sources,
                              inputs=sources + libs, output=output)
                continue
        script = next((a for a in argv if a.endswith(".py")), None)
        name = Path(script).stem if script else line[:60]
        jobs.append(Job(name, run=line, sources=[a for a in argv if a.endswith((".py", ".swift"))]))
    if pending is not None:
        jobs.append(Job(pending.name, run=shlex.join(pending.compile or []), sources=pending.sources))
    for job in jobs:
        job.group = classify(job.sources) if job.sources else "tools"
    return jobs


class Hasher:
    def __init__(self) -> None:
        self.cache: dict[str, str] = {}

    def file(self, path: str) -> str:
        if path not in self.cache:
            self.cache[path] = hashlib.sha256((ROOT / path).read_bytes()).hexdigest()
        return self.cache[path]


def compiler_identity(argv: list[str]) -> str:
    compiler = argv[:argv.index("-parse-as-library")]
    compiler = [c for c in compiler if not c.startswith("-")]
    result = subprocess.run([*compiler, "--version"], cwd=ROOT, text=True,
                            capture_output=True, check=True)
    return result.stdout + result.stderr


def compute_keys(jobs: list[Job]) -> None:
    hasher = Hasher()
    identities: dict[str, str] = {}
    for job in jobs:
        if job.compile is None:
            continue
        head = " ".join(job.compile[:2])
        if head not in identities:
            identities[head] = compiler_identity(job.compile)
        digest = hashlib.sha256()
        digest.update(json.dumps([identities[head], platform.platform(), job.compile]).encode())
        for path in job.inputs:
            digest.update(hasher.file(path).encode())
        job.key = digest.hexdigest()


def changed_files(base: str) -> set[str]:
    def git(*args: str) -> list[str]:
        return subprocess.run(["git", *args], cwd=ROOT, check=True, text=True,
                              capture_output=True).stdout.split()
    return set(git("diff", "--name-only", base)) | set(git("ls-files", "--others", "--exclude-standard"))


def read_stamp(path: Path) -> str:
    try:
        return path.read_text().strip()
    except OSError:
        return ""


def execute(argv: list[str] | str, shell: bool = False) -> tuple[int, str]:
    result = subprocess.run(argv, cwd=ROOT, shell=shell, text=True, errors="replace",
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            stdin=subprocess.DEVNULL)
    return result.returncode, result.stdout


def run_job(job: Job, stamps: Path, force: bool, rerun: bool) -> tuple[str, float, str]:
    start = time.monotonic()
    if job.compile is None:
        code, out = execute(job.run, shell=True)
        return ("pass" if code == 0 else "FAIL"), time.monotonic() - start, out

    built, passed = stamps / f"{job.name}.built", stamps / f"{job.name}.passed"
    fresh = not force and read_stamp(built) == job.key and (ROOT / job.output).exists()
    if fresh and not rerun and read_stamp(passed) == job.key:
        return "cached", 0.0, ""
    passed.unlink(missing_ok=True)
    log = ""
    if not fresh:
        built.unlink(missing_ok=True)
        code, log = execute(job.compile)
        if code != 0:
            return "FAIL", time.monotonic() - start, log
        built.write_text(job.key)
    code, out = execute([job.run])
    if code == 0:
        passed.write_text(job.key)
    return ("pass" if code == 0 else "FAIL"), time.monotonic() - start, log + out


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("filters", nargs="*", help="group names or substrings of test names")
    parser.add_argument("--make", default="make")
    parser.add_argument("--make-arg", action="append", default=[])
    parser.add_argument("--target", default="host-test-serial")
    parser.add_argument("--build-dir", default=".build")
    parser.add_argument("-j", "--jobs", type=int, default=os.cpu_count() or 4)
    parser.add_argument("--changed", nargs="?", const="HEAD", metavar="BASE",
                        help="only tests whose sources differ from BASE (default HEAD)")
    parser.add_argument("--rerun", action="store_true", help="rerun tests that already passed")
    parser.add_argument("--force", action="store_true", help="rebuild and rerun everything")
    parser.add_argument("--list", action="store_true")
    parser.add_argument("-v", "--verbose", action="store_true")
    args = parser.parse_args()

    make = [args.make, *args.make_arg]
    # Shared module libraries must exist before their dependents are hashed.
    subprocess.run([*make, "--no-print-directory", "-s", "host-modules"], cwd=ROOT, check=True)
    jobs = discover(make, args.target, args.build_dir)

    if args.filters:
        groups = {job.group for job in jobs}
        jobs = [j for j in jobs if any(
            j.group == f if f in groups else f in j.name for f in args.filters)]
    if args.changed:
        changed = changed_files(args.changed)
        modules_changed = any(c.startswith("Modules/") for c in changed)
        # Scripts may import or read anything in the tree, so they run for
        # any change outside documentation.
        code_changed = any(not c.endswith(".md") for c in changed)
        jobs = [j for j in jobs if changed.intersection(j.sources)
                or (modules_changed and j.group == "modules")
                or (code_changed and j.compile is None
                    and not any(s.endswith(".swift") for s in j.sources))]

    if args.list:
        for job in sorted(jobs, key=lambda j: (j.group, j.name)):
            print(f"{job.group:12} {job.name}")
        return 0

    compute_keys(jobs)
    stamps = ROOT / args.build_dir / "host-test-stamps"
    stamps.mkdir(parents=True, exist_ok=True)
    # Start the largest compilations first to shorten the tail.
    jobs.sort(key=lambda j: -sum((ROOT / s).stat().st_size for s in j.sources if (ROOT / s).exists()))

    lock = threading.Lock()
    counts = {"pass": 0, "cached": 0, "FAIL": 0}
    failures: list[str] = []

    def work(job: Job) -> None:
        status, seconds, out = run_job(job, stamps, args.force, args.rerun)
        with lock:
            counts[status] += 1
            if status == "FAIL":
                failures.append(job.name)
            if status != "cached" or args.verbose:
                print(f"[{status:>6}] {job.group}/{job.name} ({seconds:.1f}s)", flush=True)
            if out and (status == "FAIL" or args.verbose):
                print(out.rstrip(), flush=True)

    start = time.monotonic()
    with ThreadPoolExecutor(max_workers=max(1, args.jobs)) as pool:
        list(pool.map(work, jobs))
    print(f"host tests: {counts['pass']} passed, {counts['cached']} cached, "
          f"{counts['FAIL']} failed in {time.monotonic() - start:.1f}s")
    for name in sorted(failures):
        print(f"  failed: {name}", file=sys.stderr)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
