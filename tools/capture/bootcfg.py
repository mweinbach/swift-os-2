"""Files the SwiftOS bootloader reads from SWIFTOS/BOOT, and the link key."""
from __future__ import annotations

import gzip
import hashlib
import os
from pathlib import Path
import re
import secrets
import shutil
import struct

import live

DEFAULTS = ("capture", "link", "probe", "payload", "a", "b")
TARGETS = (*DEFAULTS, "setup", "reboot", "shutdown", "exit")
FILES = {"image": "IMAGE.BIN", "initrd": "INITRD.IMG", "dtb": "BOARD.DTB"}
LINK_KEYS = {
    "role": r"auto|host|device", "port": r"[A-Za-z0-9._-]+", "dwell": r"[1-9]\d*", "net": r"usb|any",
    "poke": r"on|off", "fastboot": r"on|off", "wait": r"\d+|forever", "idle": r"[1-9]\d*", "regs": r"on|off",
    "speed": r"auto|high-speed|super-speed|super-speed-plus",
}
LINK_TEMPLATE = """# USB link settings. Remove the leading # to change one.
# role auto        auto follows the cable, then tries the other role; host or device pins them
# port a600000     use only the controller whose name contains this
# dwell 12         seconds an idle port keeps one role
# speed auto       auto drops to high-speed when the link keeps resetting; or pin
#                  high-speed, super-speed, or super-speed-plus
# wait 180         seconds to wait for a connection after a capture; 0 skips
# idle 1800        seconds without commands before the link closes
# net usb          any also serves wired network interfaces
# fastboot off     on accepts fastboot over TCP port 5554 without the key
# poke off         on allows register writes
# regs on          off skips reading USB glue registers during capture
"""


class ConfigError(Exception):
    pass


def child(folder: Path, name: str) -> Path:
    if folder.is_dir():
        for p in folder.iterdir():
            if p.name.lower() == name.lower():
                return p
    return folder / name


def put(data: bytes, dest: Path):
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_name(dest.name + ".tmp")
    with open(tmp, "wb") as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, dest)
    if dest.read_bytes() != data:
        raise ConfigError(f"verification failed for {dest}")


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def parse(text: str) -> dict:
    out = {}
    for line in text.splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            k, _, v = line.partition(" ")
            out.setdefault(k, v.strip())
    return out


def load(path: Path) -> dict:
    return parse(path.read_text(errors="replace")) if path.exists() else {}


# --------------------------------------------------------------------- key

def key_path() -> Path:
    if os.environ.get("SWIFTOS_LINK_KEY"):
        return Path(os.environ["SWIFTOS_LINK_KEY"]).expanduser()
    return Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config") / "swiftos" / "link.key"


def read_key(path: Path) -> bytes:
    key = path.read_bytes().strip() if path.exists() else b""
    if key and not (16 <= len(key) <= 200 and all(0x20 < c < 0x7f for c in key)):
        raise ConfigError(f"{path} does not hold a valid link key")
    return key


def save_key(path: Path, key: bytes):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "wb") as f:
        f.write(key + b"\n")


def pair(boot: Path) -> bytes:
    """Gives the drive this computer's link key, creating one if needed."""
    host, drive = key_path(), child(boot, "LINK.KEY")
    key = read_key(host) or read_key(drive) or secrets.token_hex(24).encode()
    if not host.exists():
        save_key(host, key)
    if read_key(drive) != key:
        put(key + b"\n", drive)
    return key


# ----------------------------------------------------------------- payload

def image_kind(b: bytes) -> str:
    if b[:4] == b"\x7fELF":
        if len(b) < 64 or b[4] != 2 or struct.unpack_from("<H", b, 18)[0] != 183:
            raise ConfigError("this ELF file is not a 64-bit AArch64 executable")
        return "elf"
    if b[:2] == b"MZ":
        pe = struct.unpack_from("<I", b, 0x3c)[0] if len(b) >= 0x40 else 0
        if pe < 0x40 or b[pe:pe + 4] != b"PE\0\0" or struct.unpack_from("<H", b, pe + 4)[0] != 0xaa64:
            raise ConfigError("this is not an AArch64 EFI application")
        return "linux-efi" if b[4:8] == b"zimg" or b[0x38:0x3c] == b"ARMd" else "efi"
    if b[0x38:0x3c] == b"ARMd":
        return "linux"
    if b[8:16] == b"SWKERN01":
        return "swiftos"
    if b[:2] == b"\x1f\x8b" or b[:4] == b"\x28\xb5\x2f\xfd":
        raise ConfigError("decompress this image first")
    if b[:8] == b"ANDROID!":
        raise ConfigError("Android boot images are not supported; extract the kernel and initrd")
    return "raw"


def add_payload_args(p, prefix=""):
    g = p.add_argument_group("payload")
    f = lambda n: f"--{prefix}{n}"  # noqa: E731
    if prefix:
        g.add_argument("--payload", metavar="FILE", help="EFI, ELF, Linux, or raw image to install in a boot slot")
    g.add_argument(f("name"), dest="p_name", metavar="NAME", help="label shown in the boot menu")
    g.add_argument(f("initrd"), dest="p_initrd", metavar="FILE")
    g.add_argument(f("dtb"), dest="p_dtb", metavar="FILE", help="device tree to pass, or 'auto' for the detected board")
    g.add_argument(f("args"), dest="p_args", metavar="ARGS", help="command line")
    g.add_argument(f("load"), dest="p_load", metavar="ADDR", help="physical address for a raw image")
    g.add_argument(f("entry"), dest="p_entry", metavar="OFFSET", help="entry offset inside a raw image")
    g.add_argument(f("mmu"), dest="p_mmu", choices=("on", "off"), help="keep firmware's MMU on for raw or ELF entry")
    g.add_argument(f("return"), dest="p_return", choices=("link", "reset"),
                   help="let a SwiftOS kernel pass its log to the USB link when it ends")
    g.add_argument(f("raw"), dest="p_raw", action="store_true", help="accept a headerless raw image")


def unpack_zboot(b: bytes) -> bytes:
    """The plain Arm64 Image inside an EFI zboot kernel, which kexec accepts."""
    off, size = struct.unpack_from("<II", b, 8)
    kind, body = b[0x18:0x38].split(b"\0")[0], b[off:off + size]
    if kind == b"gzip":
        return gzip.decompress(body)
    if kind == b"zstd":
        return live.unzstd(body)
    raise ConfigError(f"cannot unpack a {kind.decode('ascii', 'replace')} kernel")


class Payload:
    def __init__(self, image: bytes, name: str, initrd=None, dtb=None, settings=None, raw=False):
        if not image or len(image) > 1 << 30:
            raise ConfigError("the image is empty or larger than 1 GiB")
        self.kind = image_kind(image)
        if self.kind == "raw" and not raw:
            raise ConfigError(f"{name} has no EFI, ELF, or Linux header; pass --raw (or --payload-raw) to boot it anyway")
        if dtb and dtb[:4] != b"\xd0\x0d\xfe\xed":
            raise ConfigError("the payload device tree is not a compiled device tree")
        self.files = {k: v for k, v in (("image", image), ("initrd", initrd), ("dtb", dtb)) if v}
        self.settings = {"name": re.sub(r"[^\x20-\x7e]|[;\\]", "_", name)[:48].strip() or "payload", **(settings or {})}
        if self.kind in ("linux", "linux-efi", "swiftos") and not dtb:
            self.settings.setdefault("tree", "auto")
        args = self.settings.get("args", "")
        if len(args) > 1500 or not re.fullmatch(r"[\x20-\x7e]*", args) or ";" in args:
            raise ConfigError("payload arguments must be printable ASCII without ';', up to 1500 characters")

    @classmethod
    def from_args(cls, path, a):
        settings = {}
        dtb = None
        if a.p_dtb in ("auto", "none"):
            settings["tree"] = a.p_dtb
        elif a.p_dtb:
            dtb = Path(a.p_dtb).read_bytes()
        for k in ("args", "mmu", "return"):
            if getattr(a, f"p_{k}"):
                settings[k] = getattr(a, f"p_{k}")
        for k in ("load", "entry"):
            v = getattr(a, f"p_{k}")
            if v is not None:
                try:
                    settings[k] = hex(int(v, 0))
                except ValueError:
                    raise ConfigError(f"--{k} needs a number") from None
        initrd = Path(a.p_initrd).read_bytes() if a.p_initrd else None
        return cls(Path(path).read_bytes(), a.p_name or Path(path).name, initrd, dtb, settings, a.p_raw)

    def config(self) -> str:
        return ";".join(f"{k} {v}" for k, v in self.settings.items())

    def slot_config(self) -> bytes:
        lines = [f"name {self.settings['name']}"]
        lines += [f"{k} {FILES[k]} {sha(v)}" for k, v in self.files.items()]
        lines += [f"{k} {v}" for k, v in self.settings.items() if k != "name"]
        return ("\n".join(lines) + "\n").encode()


# ------------------------------------------------------------------- drive

def read_state(boot: Path) -> dict:
    s = load(child(boot, "STATE.CFG"))
    return {k: s.get(k) or "none" for k in ("active", "once", "trial", "failed")}


def write_state(boot: Path, state: dict):
    text = "".join(f"{k} {state.get(k, 'none')}\n" for k in ("active", "once", "trial", "failed"))
    put((text + " " * (127 - len(text)) + "\n").encode(), child(boot, "STATE.CFG"))


def slot_dir(boot: Path, slot: str) -> Path:
    if slot not in ("a", "b"):
        raise ConfigError("the slot is a or b")
    return child(boot, slot.upper())


def slot_info(boot: Path, slot: str):
    return load(child(slot_dir(boot, slot), "SLOT.CFG")) or None


def spare(boot: Path) -> str:
    active = read_state(boot)["active"]
    if active in ("a", "b"):
        return "b" if active == "a" else "a"
    return "b" if slot_info(boot, "a") and not slot_info(boot, "b") else "a"


def install(boot: Path, payload: Payload, slot=None) -> str:
    slot = slot or spare(boot)
    d = slot_dir(boot, slot)
    state = read_state(boot)
    if d.exists():
        shutil.rmtree(d)
    for k, v in payload.files.items():
        put(v, d / FILES[k])
    put(payload.slot_config(), d / "SLOT.CFG")  # Written last, so a partial slot is ignored.
    write_state(boot, {k: "none" if v == slot and k != "active" else v for k, v in state.items()})
    return slot


def write_menu(boot: Path, default=None, timeout=None, serial=None):
    path = child(boot, "MENU.CFG")
    old = load(path)
    default = default or old.get("default") or "capture"
    if default not in DEFAULTS and default != "disk":
        raise ConfigError(f"default must be one of {', '.join(DEFAULTS)}")
    timeout = int(timeout if timeout is not None else old.get("timeout", 8))
    if not 0 <= timeout <= 600:
        raise ConfigError("the menu timeout is 0 to 600 seconds")
    serial = ("serial" in old) if serial is None else serial
    kept = "".join(f"{k} {old[k]}".rstrip() + "\n" for k in ("installed", "root", "control") if k in old)
    put(f"default {default}\ntimeout {timeout}\n{'serial' + chr(10) if serial else ''}{kept}".encode(), path)
    if not child(boot, "STATE.CFG").exists():
        write_state(boot, {})


def write_link_config(boot: Path, changes: dict):
    path = child(boot, "LINK.CFG")
    for k, v in changes.items():
        if k not in LINK_KEYS:
            raise ConfigError(f"unknown link setting {k}; known: {', '.join(LINK_KEYS)}")
        if not re.fullmatch(LINK_KEYS[k], v):
            raise ConfigError(f"invalid value {v!r} for link setting {k}")
    # A file holding only an older template is refreshed.
    if path.exists() and not changes and (load(path) or path.read_bytes() == LINK_TEMPLATE.encode()):
        return
    merged = {**load(path), **changes}
    put((LINK_TEMPLATE + "".join(f"{k} {v}\n" for k, v in merged.items())).encode(), path)


def parse_settings(items) -> dict:
    out = {}
    for item in items or ():
        k, sep, v = item.replace(" ", "=", 1).partition("=")
        if not sep:
            raise ConfigError(f"expected KEY=VALUE, got {item!r}")
        out[k] = v
    return out


def describe(boot: Path) -> str:
    if not child(boot, "MENU.CFG").exists():
        return "no boot menu on this drive"
    menu, state = load(child(boot, "MENU.CFG")), read_state(boot)
    lines = [f"default {menu.get('default', 'capture')} after {menu.get('timeout', 8)} s"]
    if "installed" in menu:
        lines.append(f"installed root {menu.get('root', '?')}")
    lines += [f"{k} {v}" for k, v in state.items() if v != "none"]
    for s in "ab":
        c = slot_info(boot, s)
        lines.append(f"slot {s}: " + (c.get("name", c.get("image", "?").split()[0]) if c else "empty"))
    lines.append("link: " + ("paired" if child(boot, "LINK.KEY").exists() else "off")
                 + "".join(f" {k}={v}" for k, v in load(child(boot, "LINK.CFG")).items())
                 + (" serial" if "serial" in menu else ""))
    return "\n".join(lines)
