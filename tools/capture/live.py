"""Builds the live Linux capture system: a prebuilt mainline kernel, a
BusyBox initramfs holding only the drivers the target boards need, and the
device trees the UEFI probe chooses from.

Nothing from Linux is stored in this repository. Packages are downloaded
into a cache and checked before use.
"""
from __future__ import annotations

import base64
import ctypes
import ctypes.util
import fnmatch
import gzip
import hashlib
import io
import json
import lzma
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tarfile
import urllib.request
import zlib

import decode

HERE = Path(__file__).resolve().parent
FORMAT = 3

KERNEL_URL = "https://kernel.ubuntu.com/mainline/v7.4/arm64/"
KERNEL_BUILD = "7.4.0-070400.202612202132_arm64.deb"
KERNEL_PACKAGES = {
    f"linux-image-unsigned-7.4.0-070400-generic_{KERNEL_BUILD}":
        "ba613fac056a5c0aac1874e998cfa1f8b7a14f25a6ee916cf9f2692445d7b059",
    f"linux-modules-7.4.0-070400-generic_{KERNEL_BUILD}":
        "9d617396972306291e7a1251a3d53564edef339b31f8f9a1869b3660fd8e7220",
}
ALPINE_URL = "https://dl-cdn.alpinelinux.org/alpine/latest-stable/main/aarch64/"

G, M, X1 = "snapdragon-x2-glymur", "snapdragon-x2-mahua", "snapdragon-x1"
# (device tree, SoC family, SMBIOS vendor, SMBIOS model substring)
BOARDS = [
    ("glymur-lenovo-yoga-slim7x", G, "lenovo", "83QR"),
    ("glymur-lenovo-yoga-slim7x", G, "lenovo", "14Q8Y11"),
    ("glymur-asus-zenbook-a16-ux3607oa", G, "asus", "UX3607OA"),
    ("glymur-asus-zenbook-a14-ux3407na", G, "asus", "UX3407NA"),
    ("glymur-hp-elitebook-x-g2q", G, "hp", "EliteBook X G2q"),
    ("mahua-lenovo-thinkpad-t14s-gen7-lcd", M, "lenovo", "22A7"),
    ("mahua-lenovo-thinkpad-t14s-gen7-lcd", M, "lenovo", "22A8"),
    ("x1e80100-lenovo-yoga-slim7x", X1, "lenovo", "83ED"),
    ("x1e80100-lenovo-yoga-slim7x", X1, "lenovo", "14Q8X9"),
    ("x1e78100-lenovo-thinkpad-t14s", X1, "lenovo", "21N1"),
    ("x1e78100-lenovo-thinkpad-t14s", X1, "lenovo", "21N2"),
    ("x1p42100-lenovo-thinkbook-16", X1, "lenovo", "21NH"),
    ("x1e80100-asus-vivobook-s15", X1, "asus", "S5507QA"),
    ("x1e80100-asus-zenbook-a14", X1, "asus", "UX3407RA"),
    ("x1p42100-asus-zenbook-a14", X1, "asus", "UX3407QA"),
    ("x1e80100-dell-xps13-9345", X1, "dell", "XPS 13 9345"),
    ("x1e80100-dell-latitude-7455", X1, "dell", "Latitude 7455"),
    ("x1e80100-dell-inspiron-14-plus-7441", X1, "dell", "Inspiron 14 Plus 7441"),
    ("x1e80100-hp-elitebook-ultra-g1q", X1, "hp", "EliteBook Ultra G1q"),
    ("x1e80100-hp-omnibook-x14", X1, "hp", "14-fe0"),
    ("x1p42100-hp-omnibook-x14", X1, "hp", "14-fe1"),
    ("x1e80100-honor-magicbook-art-14", X1, "honor", "MRO-XXX"),
]

# Drivers are chosen by matching device tree compatibles. These areas are
# left out: they are not needed for capture, or could disturb the machine.
SKIP = ("sound/", "kernel/", "samples/", "drivers/net/", "drivers/media/", "drivers/bluetooth/",
        "drivers/watchdog/", "drivers/staging/", "drivers/comedi/", "drivers/infiniband/", "drivers/crypto/",
        "drivers/misc/fastrpc", "drivers/cpufreq/", "drivers/soc/qcom/apr", "drivers/usb/serial/", "drivers/usb/misc/",
        "drivers/usb/gadget/", "fs/pstore/")

# Loaded by name: buses and filesystems that no device tree names.
ALWAYS = ["usb_storage", "uas", "nvme", "mmc_block", "sd_mod", "xhci_plat_hcd", "xhci_pci", "dwc3",
          "vfat", "nls_cp437", "nls_iso8859_1", "nls_ascii", "nls_utf8", "ntfs3", "ntfs", "exfat",
          "hid", "hid_generic", "hid_multitouch", "usbhid", "i2c_hid_acpi", "i2c_hid_of", "i2c_dev",
          "gpio_keys", "leds_gpio", "socinfo", "rpmsg_ns", "qrtr", "qrtr_smd", "qcom_pd_mapper",
          "pmic_glink_altmode", "ucsi_glink", "qcom_battmgr", "typec_displayport", "qcom_spmi_adc_tm5_gen3",
          "governor_simpleondemand", "virtio_blk", "virtio_pci", "virtio_input", "rtc_pl031",
          # Report CPU frequencies and the services firmware offers.
          "scmi_cpufreq", "scmi_perf_domain", "scmi_pm_domain", "scmi_hwmon", "arm_scmi_powercap",
          "qcom_cpufreq_hw", "cppc_cpufreq", "arm_smccc_trng", "arm_spe_pmu"]
# Loaded only when the USB link starts: a serial and network gadget for the
# device role, and class drivers for the host role.
LINK = ["libcomposite", "usb_f_acm", "usb_f_ncm", "cdc_ncm", "cdc_ether", "cdc_eem", "rndis_host", "bridge"]
# Started only after the first snapshot is safely on the drive.
LATE = re.compile(r"drivers/(remoteproc/|rpmsg/|soc/qcom/(pmic_glink|qcom_pd_mapper|pdr_)|usb/typec/ucsi/|"
                  r"power/supply/qcom_battmgr|gpu/drm/msm/|gpu/drm/panel/|cpufreq/)|net/qrtr/")
# Coprocessors need their message transport before they start. Without it
# they fail and retry ten seconds later.
FIRST = re.compile(r"net/qrtr/|drivers/rpmsg/|drivers/soc/qcom/(qcom_pd_mapper|pdr_)")
DISPLAY = re.compile(r"drivers/gpu/drm/(msm|panel)/")

CMDLINE = ("console=tty0 clk_ignore_unused pd_ignore_unused regulator_ignore_unused "
           "efi=noruntime efi_pstore.pstore_disable=1 loglevel=4 vt.global_cursor_default=0 "
           "fbcon=nodefer panic=30")


class LiveError(Exception):
    pass


# ---------------------------------------------------------------- download

def fetch(url, dest: Path, sha256=None):
    if dest.exists() and (sha256 is None or digest(dest) == sha256):
        return dest
    dest.parent.mkdir(parents=True, exist_ok=True)
    part = dest.with_name(dest.name + ".part")
    print(f"downloading {dest.name}", flush=True)
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "swiftos-capture"})
        with urllib.request.urlopen(req, timeout=60) as r, open(part, "wb") as f:
            total, done, shown = int(r.headers.get("Content-Length") or 0), 0, -1
            while chunk := r.read(1 << 20):
                f.write(chunk)
                done += len(chunk)
                if total > 20 << 20 and done * 10 // total != shown:
                    shown = done * 10 // total
                    print(f"  {done >> 20} of {total >> 20} MiB", flush=True)
    except OSError as e:
        raise LiveError(f"could not download {url}: {e}") from e
    if sha256 and digest(part) != sha256:
        part.unlink()
        raise LiveError(f"checksum mismatch for {dest.name}")
    os.replace(part, dest)
    return dest


def digest(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(1 << 20):
            h.update(chunk)
    return h.hexdigest()


def deb_members(path: Path):
    """Yields (name, bytes) for regular files in a .deb."""
    with open(path, "rb") as f:
        if f.read(8) != b"!<arch>\n":
            raise LiveError(f"{path} is not a Debian package")
        while header := f.read(60):
            name, size = header[:16].decode().strip().rstrip("/"), int(header[48:58])
            if name.startswith("data.tar"):
                raw = io.BytesIO(f.read(size))
                if name.endswith(".zst"):
                    raw = io.BytesIO(unzstd(raw.getvalue()))
                with tarfile.open(fileobj=raw, mode="r|*") as tar:
                    for m in tar:
                        if m.isfile():
                            yield m.name[2:] if m.name.startswith("./") else m.name, tar, m
                return
            f.seek(size + (size & 1), 1)
    raise LiveError(f"{path} has no data archive")


def busybox(cache: Path) -> bytes:
    cached = cache / "busybox.static"
    if cached.exists():
        return cached.read_bytes()
    index = fetch(ALPINE_URL + "APKINDEX.tar.gz", cache / "APKINDEX.tar.gz")
    with tarfile.open(fileobj=io.BytesIO(gzip.decompress(index.read_bytes()))) as tar:
        text = tar.extractfile("APKINDEX").read().decode()
    index.unlink()
    entry = next((dict(l.split(":", 1) for l in block.splitlines() if ":" in l)
                  for block in text.split("\n\n") if "\nP:busybox-static\n" in "\n" + block), None)
    if not entry:
        raise LiveError("busybox-static not found in the Alpine index")
    name = f"busybox-static-{entry['V']}.apk"
    apk = fetch(ALPINE_URL + name, cache / name)
    return unpack_apk(apk.read_bytes(), entry["C"], cached)


def unpack_apk(data: bytes, checksum: str, cached: Path) -> bytes:
    # An apk is concatenated gzip streams: signature, control, data. The
    # index pins the control stream, which pins the data stream.
    d = zlib.decompressobj(31)
    d.decompress(data)
    rest = d.unused_data
    d = zlib.decompressobj(31)
    control = d.decompress(rest)
    control_raw, payload = rest[:len(rest) - len(d.unused_data)], d.unused_data
    if "Q1" + base64.b64encode(hashlib.sha1(control_raw).digest()).decode() != checksum:
        raise LiveError("BusyBox package does not match the Alpine index")
    with tarfile.open(fileobj=io.BytesIO(control), ignore_zeros=True) as tar:
        info = tar.extractfile(".PKGINFO").read().decode()
    if f"datahash = {hashlib.sha256(payload).hexdigest()}" not in info:
        raise LiveError("BusyBox package contents are corrupt")
    with tarfile.open(fileobj=io.BytesIO(gzip.decompress(payload))) as tar:
        binary = tar.extractfile("bin/busybox.static").read()
    cached.write_bytes(binary)
    return binary


# ----------------------------------------------------------- decompression

_zstd = None


def zstd_backend():
    global _zstd
    if _zstd:
        return _zstd
    try:
        from compression import zstd  # Python 3.14+
        _zstd = ("py", zstd.decompress)
        return _zstd
    except ImportError:
        pass
    for lib in (ctypes.util.find_library("zstd"), "/opt/homebrew/lib/libzstd.dylib", "/usr/local/lib/libzstd.dylib"):
        try:
            z = ctypes.CDLL(lib) if lib else None
        except OSError:
            z = None
        if z:
            z.ZSTD_getFrameContentSize.restype = ctypes.c_ulonglong
            z.ZSTD_getFrameContentSize.argtypes = [ctypes.c_char_p, ctypes.c_size_t]
            z.ZSTD_decompress.restype = ctypes.c_size_t
            z.ZSTD_decompress.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_char_p, ctypes.c_size_t]
            z.ZSTD_isError.restype = ctypes.c_uint
            z.ZSTD_isError.argtypes = [ctypes.c_size_t]

            def run(b, z=z):
                size = z.ZSTD_getFrameContentSize(b, len(b))
                if size >= 1 << 62:
                    return subprocess.run(["zstd", "-dcq"], input=b, capture_output=True, check=True).stdout
                buf = ctypes.create_string_buffer(size)
                n = z.ZSTD_decompress(buf, size, b, len(b))
                if z.ZSTD_isError(n):
                    raise LiveError("corrupt zstd data")
                return buf.raw[:n]
            _zstd = ("lib", run)
            return _zstd
    if shutil.which("zstd"):
        _zstd = ("cli", lambda b: subprocess.run(["zstd", "-dcq"], input=b, capture_output=True, check=True).stdout)
        return _zstd
    hint = "brew install zstd" if sys.platform == "darwin" else "install the zstd package"
    raise LiveError(f"unpacking kernel modules needs zstd; {hint}")


def unzstd(b):
    return zstd_backend()[1](b)


def unpack_module(name, b):
    if name.endswith(".zst"):
        return unzstd(b)
    if name.endswith(".xz"):
        return lzma.decompress(b)
    if name.endswith(".gz"):
        return gzip.decompress(b)
    return b


# ----------------------------------------------------------------- modules

def modname(path):
    return re.sub(r"\.ko(\.\w+)?$", "", path.rsplit("/", 1)[-1]).replace("-", "_")


def modinfo(b):
    """Parses the .modinfo section of a 64-bit ELF module."""
    if b[:4] != b"\x7fELF" or len(b) < 64:
        return {}
    shoff, = struct.unpack_from("<Q", b, 0x28)
    shentsize, shnum, shstrndx = struct.unpack_from("<HHH", b, 0x3A)

    def section(i):
        name, _, _, _, off, size = struct.unpack_from("<IIQQQQ", b, shoff + i * shentsize)
        return name, off, size

    _, stroff, _ = section(shstrndx)
    info = {}
    for i in range(shnum):
        name, off, size = section(i)
        if b[stroff + name:stroff + name + 9] == b".modinfo\0":
            for item in b[off:off + size].decode("utf-8", "replace").split("\0"):
                k, sep, v = item.partition("=")
                if sep:
                    info.setdefault(k, []).append(v)
    return info


def tree_compatibles(blob):
    found = set()
    for _, props in decode.fdt_nodes(blob):
        for c in decode.strs(props.get("compatible", b"")):
            found.add(c)
    return found


def repair_tree(blob):
    """Enables an SPMI power chip that a board tree left disabled while
    enabling one of its children. Linux 7.4's Yoga Slim 7x tree does this to
    the chip holding a USB repeater, and the missing controller then stops
    USB-C management on every port. Returns (tree, repaired paths)."""
    nodes = dict(decode.fdt_nodes(blob))
    broken = {path.rsplit("/", 1)[0] for path, p in nodes.items() if p.get("status") in (b"okay\0", b"ok\0")}
    broken = {b for b in broken if nodes.get(b, {}).get("status") == b"disabled\0"
              and "qcom,spmi-pmic" in decode.strs(nodes[b].get("compatible", b""))}
    if not broken:
        return blob, []
    out = bytearray(blob)
    off, soff = struct.unpack_from(">II", blob, 8)
    stack, o = [], off
    while o + 4 <= len(blob):
        tok = struct.unpack_from(">I", blob, o)[0]
        o += 4
        if tok == 1:
            end = blob.index(b"\0", o)
            stack.append(blob[o:end].decode("ascii", "replace"))
            o = (end + 4) & ~3
        elif tok == 2:
            stack.pop()
        elif tok == 3:
            n, name = struct.unpack_from(">II", blob, o)
            if "/".join(stack) in broken and blob[soff + name:soff + name + 7] == b"status\0":
                # "okay" is shorter, so the spare word becomes a no-op.
                out[o:o + 20] = struct.pack(">II", 5, name) + b"okay\0\0\0\0" + struct.pack(">I", 4)
            o = (o + 8 + n + 3) & ~3
        elif tok != 4:
            break
    return bytes(out), sorted(broken)


def connector_map(blob):
    """(board, connector node, controller node) for each USB-C connector
    wired to a dual-role controller."""
    nodes = dict(decode.fdt_nodes(blob))
    board = (decode.strs(nodes.get("/", {}).get("compatible", b"")) or ["-"])[0]
    handles = {p["phandle"]: path for path, p in nodes.items() if len(p.get("phandle", b"")) == 4}
    found = []
    for path, p in nodes.items():
        if "usb-c-connector" not in decode.strs(p.get("compatible", b"")):
            continue
        targets = [path.rsplit("/", 1)[0]]
        for sub, q in nodes.items():
            if sub.startswith(path + "/") and q.get("remote-endpoint") in handles:
                targets.append(re.sub(r"/(ports/)?port(@\w+)?/endpoint(@\w+)?$", "", handles[q["remote-endpoint"]]))
        hit = next((t for t in targets if "usb-role-switch" in nodes.get(t, {})), None)
        if hit:
            found.append((board, path, hit))
    return found


def alias_matches(alias, compatibles, short):
    m = re.fullmatch(r"of:N[^T]*T[^C]*C(.+?)(C\*)?", alias)
    if m:
        c = m.group(1)
        if c in compatibles:
            return True
        return "*" in c and len(c) > 4 and any(fnmatch.fnmatchcase(x, c) for x in compatibles)
    bus, _, ident = alias.partition(":")
    return bus in ("i2c", "spi", "spmi") and ident in short


def select(modules, compatibles, display=False):
    """modules: {name: (path, info)}. Returns the chosen names."""
    short = {c.split(",", 1)[-1] for c in compatibles}
    chosen = {m for m in ALWAYS if m in modules}
    for name, (path, info) in modules.items():
        if path.startswith(SKIP):
            continue
        if not display and DISPLAY.match(path):
            continue
        if any(alias_matches(a, compatibles, short) for a in info.get("alias", [])):
            chosen.add(name)
    return chosen


def dependencies(name, modules):
    info = modules[name][1]
    deps = [d for v in info.get("depends", []) for d in v.split(",") if d]
    for v in info.get("softdep", []):
        words = v.split()
        if "pre:" in words:
            for w in words[words.index("pre:") + 1:]:
                if w == "post:":
                    break
                deps.append(w)
    return [d.replace("-", "_") for d in deps if d.replace("-", "_") in modules]


def closure(names, modules):
    """Dependencies first, then transports, then the rest by name."""
    order, seen = [], set()

    def visit(n):
        if n in seen:
            return
        seen.add(n)
        for d in dependencies(n, modules):
            visit(d)
        order.append(n)
    for n in sorted(names, key=lambda n: (not FIRST.match(modules[n][0]), n)):
        visit(n)
    return order


# --------------------------------------------------------------- initramfs

class Cpio:
    def __init__(self):
        self.out = io.BytesIO()
        self.ino = 1
        self.dirs = set()

    def _entry(self, name, mode, data=b"", rdev=(0, 0)):
        raw = name.encode() + b"\0"
        fields = (self.ino, mode, 0, 0, 1, 0, len(data), 0, 0, rdev[0], rdev[1], len(raw), 0)
        self.ino += 1
        head = b"070701" + b"".join(b"%08X" % f for f in fields) + raw
        self.out.write(head + bytes(-len(head) % 4) + data + bytes(-len(data) % 4))

    def dir(self, name):
        parts = name.strip("/").split("/")
        for i in range(1, len(parts) + 1):
            d = "/".join(parts[:i])
            if d and d not in self.dirs:
                self.dirs.add(d)
                self._entry(d, 0o040755)

    def file(self, name, data, mode=0o644):
        if "/" in name:
            self.dir(name.rsplit("/", 1)[0])
        self._entry(name, 0o100000 | mode, data)

    def link(self, name, target):
        if "/" in name:
            self.dir(name.rsplit("/", 1)[0])
        self._entry(name, 0o120777, target.encode())

    def finish(self):
        self._entry("TRAILER!!!", 0)
        data = self.out.getvalue()
        return data + bytes(-len(data) % 512)


def initramfs(shell, helper, index, blobs, order, linkd=None, link=(), wiring=()):
    c = Cpio()
    for d in ("bin", "sbin", "dev", "proc", "sys", "tmp", "run", "mnt", "etc", "lib/firmware", "lib/modules"):
        c.dir(d)
    c._entry("dev/console", 0o020600, rdev=(5, 1))
    c.file("bin/busybox", shell, 0o755)
    c.link("bin/sh", "busybox")
    c.file("init", (HERE / "live-init.sh").read_bytes(), 0o755)
    c.file("etc/collect.sh", (HERE / "collect-linux.sh").read_bytes(), 0o755)
    if helper:
        c.file("bin/hwprobe", helper, 0o755)
    if linkd:
        c.file("bin/linkd", linkd, 0o755)
        c.file("etc/link.sh", (HERE / "link.sh").read_bytes(), 0o755)
        c.file("etc/link-usb.sh", (HERE / "link-usb.sh").read_bytes(), 0o755)
        c.file("etc/link-wiring", "".join(" ".join(w) + "\n" for w in sorted(set(wiring))).encode())
        extra = [n for n in link if n not in order]
        for n in extra:
            c.file(f"lib/modules/{n}.ko", blobs[n])
        c.file("etc/modules.link", "".join(f"{n}\n" for n in extra).encode())
    early, late = [], []
    for n in order:
        c.file(f"lib/modules/{n}.ko", blobs[n])
        # A module that depends on a late one must load late too.
        is_late = bool(LATE.search(index[n][0])) or any(d in late for d in dependencies(n, index))
        (late if is_late else early).append(n)
    c.file("etc/modules.early", "".join(f"{n}\n" for n in early).encode())
    c.file("etc/modules.late", "".join(f"{n}\n" for n in late).encode())
    return gzip.compress(c.finish(), 6, mtime=0)


# ------------------------------------------------------------------- build

def wanted(rel, key, info):
    if key in ALWAYS or key in LINK:
        return True
    return not rel.startswith(SKIP) and any(
        a.startswith(("of:", "i2c:", "spi:", "spmi:")) for a in info.get("alias", []))


def extract(packages, work: Path):
    """Unpacks the kernel, device trees, and candidate modules once."""
    stamp = work / "ready"
    if stamp.exists():
        return
    shutil.rmtree(work, ignore_errors=True)
    (work / "dtb").mkdir(parents=True)
    (work / "modules").mkdir()
    print("unpacking kernel modules...", flush=True)
    index = {}
    for pkg in packages:
        for name, tar, m in deb_members(pkg):
            base = name.rsplit("/", 1)[-1]
            if re.match(r"boot/vmlinuz-", name):
                (work / "vmlinuz").write_bytes(tar.extractfile(m).read())
            elif "/device-tree/" in name and base.endswith(".dtb"):
                (work / "dtb" / base).write_bytes(tar.extractfile(m).read())
            elif "/kernel/" in name and re.search(r"\.ko(\.\w+)?$", base):
                rel = name.split("/kernel/", 1)[1]
                blob = unpack_module(base, tar.extractfile(m).read())
                info = {k: v for k, v in modinfo(blob).items() if k in ("alias", "depends", "softdep")}
                key = modname(base)
                index[key] = [rel, info]
                if wanted(rel, key, info):
                    (work / "modules" / f"{key}.ko").write_bytes(blob)
    if not (work / "vmlinuz").exists():
        raise LiveError("no kernel found in the packages")
    # Pull in dependencies that live outside the searched directories.
    modules = {k: tuple(v) for k, v in index.items()}
    have = [p.stem for p in (work / "modules").iterdir()]
    missing = {n for n in closure(have, modules)} - set(have)
    if missing:
        for pkg in packages:
            for name, tar, m in deb_members(pkg):
                base = name.rsplit("/", 1)[-1]
                if "/kernel/" in name and ".ko" in base and modname(base) in missing:
                    (work / "modules" / f"{modname(base)}.ko").write_bytes(unpack_module(base, tar.extractfile(m).read()))
    (work / "index.json").write_text(json.dumps(index))
    stamp.write_text("")


def build(cache: Path, helper: Path | None, token: str, board=None, dtb: Path | None = None,
          display=False, extra="", options=(), packages=None, shell=None, linkd: Path | None = None):
    """Returns {file name: bytes} for SWIFTOS/LIVE."""
    if packages is None:
        zstd_backend()
        packages = [fetch(KERNEL_URL + n, cache / n, h) for n, h in KERNEL_PACKAGES.items()]
        work = cache / f"kernel-{FORMAT}"
    else:
        packages = [Path(p) for p in packages]
        work = cache / (f"custom{FORMAT}-" + hashlib.sha256("".join(digest(p) for p in packages).encode()).hexdigest()[:16])
    shell = Path(shell).read_bytes() if shell else busybox(cache)
    extract(packages, work)
    kernel = (work / "vmlinuz").read_bytes()
    if kernel[:2] != b"MZ":
        raise LiveError("the kernel is not an EFI application")

    files, config, trees = {}, [], {}

    def add(name, blob):
        if name not in trees:
            trees[name] = (f"D{len(trees):02}.DTB", blob)
            files[trees[name][0]] = blob
        return trees[name][0]

    def available(name):
        p = work / "dtb" / f"{name}.dtb"
        if not p.exists():
            return None
        blob, fixed = repair_tree(p.read_bytes())
        for path in fixed if name not in trees else ():
            print(f"{name}: enabled {path}, which this device tree leaves off")
        return blob

    if dtb:
        config.append(f"force {add('custom', Path(dtb).read_bytes())}")
    elif board == "acpi":
        config.append("acpi")
    elif board:
        names = sorted(p.stem for p in (work / "dtb").glob("*.dtb"))
        hits = [n for n in names if n == board] or [n for n in names if board in n and not n.endswith("-el2")]
        if len(hits) != 1:
            listing = "\n  ".join(hits or [n for n in names if re.match(r"(glymur|mahua|kalambo|x1)", n)])
            raise LiveError(f"--board {board} matches {len(hits)} device trees; choose one of:\n  {listing}")
        config.append(f"force {add(hits[0], available(hits[0]))}")
    else:
        for name, soc, vendor, model in BOARDS:
            blob = available(name)
            if blob:
                config.append(f"match {add(name, blob)}|{soc}|{vendor}|{model}")
        config.append("fallback")

    cmdline = " ".join([CMDLINE, f"swiftos.id={token}", *[f"swiftos.{o}=1" for o in options], extra]).strip()
    if len(cmdline) > 1500 or not cmdline.isascii() or "\n" in cmdline:
        raise LiveError("invalid kernel command line")
    config.insert(0, f"cmdline {cmdline}")
    files["BOOT.CFG"] = ("\n".join(config) + "\n").encode()

    compatibles = set()
    for _, blob in trees.values():
        compatibles |= tree_compatibles(blob)
    index = {k: tuple(v) for k, v in json.loads((work / "index.json").read_text()).items()}
    order = closure(select(index, compatibles, display), index)
    link = closure([n for n in LINK if n in index], index) if linkd else []
    blobs = {n: (work / "modules" / f"{n}.ko").read_bytes() for n in [*order, *link]}
    print(f"packing {len(blobs)} kernel modules for {len(trees)} device tree(s)...", flush=True)
    files["INITRD.IMG"] = initramfs(shell, helper.read_bytes() if helper and helper.exists() else None, index, blobs, order,
                                    linkd.read_bytes() if linkd else None, link,
                                    [w for _, blob in trees.values() for w in connector_map(blob)])
    files["VMLINUZ.EFI"] = kernel
    return files
