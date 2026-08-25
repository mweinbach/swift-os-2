#!/usr/bin/env python3
from __future__ import annotations

import argparse
import os
from pathlib import Path
import selectors
import signal
import subprocess
import sys
import time


EXPECTED = [
    "SWIFTOS:BOOT",
    "SWIFTOS:EL1",
    "SWIFTOS:BSS_OK",
    "SWIFTOS:DATA_OK",
    "SWIFTOS:FDT_OK",
    "SWIFTOS:MEMORY_READY",
    "SWIFTOS:PAGING_READY",
    "SWIFTOS:EXCEPTIONS_READY",
    "SWIFTOS:GIC_READY",
    "SWIFTOS:RAMFB_OK",
    "SWIFTOS:FRAMEBUFFER_READY",
    "SWIFTOS:SWIFT_OK",
    "SWIFTOS:TIMER_IRQ",
    "SWIFTOS:TIMER_1",
    "SWIFTOS:TIMER_2",
    "SWIFTOS:TIMER_3",
    "SWIFTOS:READY",
]


def has_complete_marker(transcript: bytes, marker: bytes) -> bool:
    return any(
        line.rstrip(b"\r\n") == marker
        for line in transcript.splitlines(keepends=True)
        if line.endswith(b"\n")
    )


def boot_once(
    qemu: str,
    kernel: Path,
    timeout: float,
    virtualization: bool,
) -> str:
    machine = "virt,gic-version=3"
    if virtualization:
        machine += ",virtualization=on"
    command = [
        qemu,
        "-machine", machine,
        "-cpu", "cortex-a72",
        "-accel", "tcg",
        "-smp", "1",
        "-m", "512M",
        "-device", "ramfb,id=ramfb0",
        "-display", "none",
        "-monitor", "none",
        "-serial", "stdio",
        "-no-reboot",
        "-kernel", str(kernel),
    ]
    process = subprocess.Popen(
        command,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=False,
        bufsize=0,
    )
    deadline = time.monotonic() + timeout
    chunks: list[bytes] = []
    selector = selectors.DefaultSelector()
    try:
        assert process.stdout is not None
        selector.register(process.stdout, selectors.EVENT_READ)
        while time.monotonic() < deadline:
            remaining = max(0.0, deadline - time.monotonic())
            if not selector.select(timeout=remaining):
                chunks.append(b"<smoke timeout>\n")
                break
            chunk = os.read(process.stdout.fileno(), 4096)
            if chunk:
                chunks.append(chunk)
                transcript = b"".join(chunks)
                if (
                    has_complete_marker(transcript, b"SWIFTOS:READY")
                    or b"SWIFTOS:PANIC" in transcript
                ):
                    break
                continue
            if process.poll() is not None:
                break
    finally:
        selector.close()
        if process.poll() is None:
            process.send_signal(signal.SIGINT)
            try:
                process.wait(timeout=1)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=1)

    return b"".join(chunks).decode("utf-8", errors="replace").replace("\r", "")


def validate(transcript: str) -> None:
    if "SWIFTOS:PANIC" in transcript:
        raise AssertionError(f"kernel panic:\n{transcript}")

    lines = iter(transcript.splitlines())
    for marker in EXPECTED:
        if not any(line == marker for line in lines):
            raise AssertionError(f"missing ordered marker {marker}:\n{transcript}")


def self_test() -> None:
    transcript = "\n".join(EXPECTED) + "\n"
    validate(transcript)

    def expect_failure(candidate: str, expected_error: str) -> None:
        try:
            validate(candidate)
        except AssertionError as error:
            if expected_error not in str(error):
                raise AssertionError(
                    f"expected {expected_error!r}, got {error!s}"
                ) from error
            return
        raise AssertionError(
            f"invalid boot transcript unexpectedly passed: {expected_error}"
        )

    for marker in ("SWIFTOS:MEMORY_READY", "SWIFTOS:PAGING_READY"):
        expect_failure(
            transcript.replace(marker + "\n", ""),
            f"missing ordered marker {marker}",
        )

    for marker in ("SWIFTOS:FDT_OK", "SWIFTOS:READY"):
        expect_failure(
            transcript.replace(marker + "\n", marker + "_BROKEN\n"),
            f"missing ordered marker {marker}",
        )

    expect_failure(
        transcript.replace(
            "SWIFTOS:MEMORY_READY\nSWIFTOS:PAGING_READY\n",
            "SWIFTOS:PAGING_READY\nSWIFTOS:MEMORY_READY\n",
        ),
        "missing ordered marker SWIFTOS:PAGING_READY",
    )
    expect_failure(
        transcript + "SWIFTOS:PANIC:SELF_TEST\n",
        "kernel panic",
    )

    if has_complete_marker(b"SWIFTOS:READY", b"SWIFTOS:READY"):
        raise AssertionError("partial READY marker unexpectedly completed a boot")
    if has_complete_marker(b"SWIFTOS:READY_BROKEN\n", b"SWIFTOS:READY"):
        raise AssertionError("suffixed READY marker unexpectedly completed a boot")
    if not has_complete_marker(b"SWIFTOS:READY\r\n", b"SWIFTOS:READY"):
        raise AssertionError("complete CRLF READY marker was not recognized")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("kernel", nargs="?", type=Path)
    parser.add_argument("--boots", type=int, default=1)
    parser.add_argument("--timeout", type=float, default=5.0)
    parser.add_argument("--virtualization", action="store_true")
    parser.add_argument("--self-test", action="store_true")
    arguments = parser.parse_args()
    if arguments.boots < 1:
        parser.error("--boots must be at least 1")
    if arguments.timeout <= 0:
        parser.error("--timeout must be greater than 0")
    if arguments.self_test:
        if arguments.kernel is not None:
            parser.error("kernel cannot be supplied with --self-test")
        try:
            self_test()
        except AssertionError as error:
            print(f"boot parser self-test failed: {error}", file=sys.stderr)
            return 1
        print("boot parser self-test passed")
        return 0
    if arguments.kernel is None:
        parser.error("kernel is required unless --self-test is used")

    qemu = os.environ.get("QEMU", "qemu-system-aarch64")
    for index in range(arguments.boots):
        transcript = boot_once(
            qemu,
            arguments.kernel.resolve(),
            arguments.timeout,
            arguments.virtualization,
        )
        try:
            validate(transcript)
        except AssertionError as error:
            print(f"boot {index + 1}/{arguments.boots} failed: {error}", file=sys.stderr)
            return 1
        entry = "EL2 handoff" if arguments.virtualization else "EL1 entry"
        print(
            f"boot {index + 1}/{arguments.boots} ({entry}): "
            "ordered serial contract passed"
        )

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
