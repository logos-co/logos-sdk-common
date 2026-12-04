#!/usr/bin/env python3
"""Audits one shared library for a phone: Android's or iOS's loader must take it, and it must
export its own interface alone (DECISIONS G910). [IMPL]

    libaudit.py --platform android-x86_64 --exports meter.map --platform-libs DIR libmeter.so
    libaudit.py --platform ios --exports meter.exports Meter.framework/Meter

It reads the file itself, so it needs no toolchain and runs on any host. Every fault is printed,
and the exit status is 1 if there is one. Dependents run it as `mobile-audit`, the toolchain's
`mobileAudit` (nix/common.nix); the check `mobile-audit-planted` (nix/android.nix) shows it naming
faults planted in libraries the NDK builds.

On both platforms:
  - the exported symbols are exactly those of `--exports` (an ld64 list, `.exports`, or a version
    script, `.map`), and `--allow-export`;
  - it needs only the platform's libraries below, and `--allow-needed`;
  - no undefined symbol matches a `--refuse` pattern (`exec*`).
Android:
  - an ELF shared object (position independent, no text relocation) for the ABI, whose SONAME is
    its file name;
  - every loaded segment is aligned to 16 KiB;
  - every undefined symbol, a weak one too, is defined by a library of `--platform-libs` that it
    needs (the NDK's stub libraries of the lowest API level), or is `--allow-undefined`.
iOS:
  - a thin arm64 dynamic library for the platform (a device, or the simulator) and for iOS 15.0,
    whose install name starts with `@rpath/`;
  - every undefined symbol is bound to a library it needs. ld64 records which one, and it resolves
    them against the SDK's libraries; a dynamic lookup or a flat namespace is a fault.
"""

import argparse
import fnmatch
import os
import re
import struct
import sys

ANDROID_NEEDED = ["libc.so", "libm.so", "libdl.so", "liblog.so"]  # I46
IOS_NEEDED = ["/usr/lib/libSystem.B.dylib", "/usr/lib/libc++.1.dylib"]
PAGE = 0x4000
MIN_IOS = (15, 0)

PLATFORMS = {
    "android-x86_64": 62,  # EM_X86_64
    "android-arm64": 183,  # EM_AARCH64
    "ios": 2,  # PLATFORM_IOS
    "ios-simulator": 7,  # PLATFORM_IOSSIMULATOR
}


class Bad(Exception):
    """A file this tool cannot read as a library."""


def cstr(data, at):
    return data[at : data.index(b"\0", at)].decode("utf-8", "replace")


class Elf:
    """The dynamic section and the dynamic symbols of a little-endian 64-bit ELF file."""

    def __init__(self, data):
        if data[:6] != b"\x7fELF\x02\x01":
            raise Bad("not a little-endian 64-bit ELF file")
        self.type, self.machine = struct.unpack_from("<HH", data, 16)
        phoff = struct.unpack_from("<Q", data, 32)[0]
        phsize, phnum = struct.unpack_from("<HH", data, 54)
        self.loads = []  # (offset, vaddr, filesz, align)
        dynamic = None
        for i in range(phnum):
            kind, _, off, vaddr, _, filesz, _, align = struct.unpack_from(
                "<IIQQQQQQ", data, phoff + i * phsize
            )
            if kind == 1:
                self.loads.append((off, vaddr, filesz, align))
            elif kind == 2:
                dynamic = (off, filesz)
        if dynamic is None:
            raise Bad("no dynamic section")
        tags = {}
        for at in range(dynamic[0], sum(dynamic), 16):
            tag, value = struct.unpack_from("<QQ", data, at)
            if tag == 0:
                break
            tags.setdefault(tag, []).append(value)
        strtab = self.offset(tags[5][0])
        self.needed = [cstr(data, strtab + v) for v in tags.get(1, [])]
        self.soname = cstr(data, strtab + tags[14][0]) if 14 in tags else None
        # DT_TEXTREL, and DF_TEXTREL in DT_FLAGS.
        self.textrel = 22 in tags or bool(tags.get(30, [0])[0] & 4)
        self.defined, self.undefined = set(), set()
        symtab = self.offset(tags[6][0])
        for i in range(1, self.symbolCount(data, tags)):
            name, info, other, shndx = struct.unpack_from("<IBBH", data, symtab + i * 24)
            if info >> 4 == 0 or info & 15 == 3:  # local, section
                continue
            if shndx == 0:
                self.undefined.add(cstr(data, strtab + name))
            elif other & 3 in (0, 3):  # default, protected
                self.defined.add(cstr(data, strtab + name))

    def offset(self, vaddr):
        for off, at, filesz, _ in self.loads:
            if at <= vaddr < at + filesz:
                return vaddr - at + off
        raise Bad("an address outside every loaded segment")

    def symbolCount(self, data, tags):
        """From the GNU hash table, whose chains end at the last symbol, or the older one."""
        if 4 in tags:  # DT_HASH: nchain
            return struct.unpack_from("<I", data, self.offset(tags[4][0]) + 4)[0]
        if 0x6FFFFEF5 not in tags:
            raise Bad("no symbol hash table")
        at = self.offset(tags[0x6FFFFEF5][0])
        nbuckets, symoffset, bloom, _ = struct.unpack_from("<IIII", data, at)
        buckets = at + 16 + bloom * 8
        last = max(struct.unpack_from(f"<{nbuckets}I", data, buckets), default=0)
        if last < symoffset:
            return symoffset  # every symbol is undefined
        chains = buckets + nbuckets * 4
        while not struct.unpack_from("<I", data, chains + (last - symoffset) * 4)[0] & 1:
            last += 1
        return last + 1


class MachO:
    """The load commands and the external symbols of a thin 64-bit Mach-O file."""

    def __init__(self, data):
        if data[:4] != b"\xcf\xfa\xed\xfe":
            raise Bad("not a thin 64-bit Mach-O file")
        self.cpu, _, self.type, ncmds, _, self.flags = struct.unpack_from("<iiIIII", data, 4)
        self.needed, self.name, self.builds = [], None, []
        symtab = None
        at = 32
        for _ in range(ncmds):
            cmd, size = struct.unpack_from("<II", data, at)
            # LC_LOAD_DYLIB, and the weak, re-exported, lazy and upward ones.
            if cmd in (0xC, 0x80000018, 0x8000001F, 0x20, 0x80000023):
                self.needed.append(cstr(data, at + struct.unpack_from("<I", data, at + 8)[0]))
            elif cmd == 0xD:  # LC_ID_DYLIB
                self.name = cstr(data, at + struct.unpack_from("<I", data, at + 8)[0])
            elif cmd == 0x32:  # LC_BUILD_VERSION
                platform, minos = struct.unpack_from("<II", data, at + 8)
                self.builds.append((platform, (minos >> 16, minos >> 8 & 255)))
            elif cmd == 2:  # LC_SYMTAB
                symtab = struct.unpack_from("<III", data, at + 8)
            at += size
        if symtab is None:
            raise Bad("no symbol table")
        symoff, nsyms, stroff = symtab
        self.defined, self.undefined = set(), {}  # undefined: name to library ordinal
        for i in range(nsyms):
            name, kind, _, desc, _ = struct.unpack_from("<IBBHQ", data, symoff + i * 16)
            if kind & 0xE0 or not kind & 1:  # a debugging symbol, or not external
                continue
            symbol = cstr(data, stroff + name)
            if kind & 0xE == 0:
                self.undefined[symbol] = desc >> 8
            elif not kind & 0x10:  # not private external
                self.defined.add(symbol)


def cName(symbol):
    """A Mach-O symbol without its C prefix; an assembler's own symbol has none."""
    return symbol.removeprefix("_")


def exportsOf(path):
    """The C names of an ld64 export list or of a version script."""
    with open(path, encoding="utf-8") as f:
        text = f.read()
    if path.endswith(".exports"):
        lines = [line.split("#")[0].strip() for line in text.splitlines()]
        names = [line for line in lines if line]
        if any(not n.startswith("_") for n in names):
            raise Bad(f"{path}: a symbol without its C prefix `_`")
        names = [cName(n) for n in names]
    elif path.endswith(".map"):
        text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
        found = re.fullmatch(r"\s*\{\s*global:(.*?)local:\s*\*;\s*\};\s*", text, flags=re.S)
        if not found:
            raise Bad(f"{path}: not `{{ global: ...; local: *; }};`")
        names = [n.strip() for n in found[1].split(";") if n.strip()]
    else:
        raise Bad(f"{path}: neither .exports nor .map")
    if not names:
        raise Bad(f"{path}: names no symbol")
    return set(names)


def auditElf(lib, opts):
    faults = []
    if lib.type != 3:
        faults.append("not a shared object (ET_DYN)")
    if lib.machine != PLATFORMS[opts.platform]:
        faults.append(f"ELF machine {lib.machine}, not {opts.platform}'s")
    if lib.textrel:
        faults.append("text relocations: not position independent")
    if lib.soname != os.path.basename(opts.library):
        faults.append(f"SONAME {lib.soname}, not the file's name")
    for off, vaddr, _, align in lib.loads:
        if align < PAGE or (vaddr - off) % PAGE:
            faults.append(f"the segment at {vaddr:#x} is aligned to {align:#x}, not 16 KiB")
    provided = set(opts.allow_undefined)
    for name in lib.needed:
        path = os.path.join(opts.platform_libs, name)
        if os.path.exists(path):
            with open(path, "rb") as f:
                provided |= Elf(f.read()).defined
    for s in sorted(lib.undefined - provided):
        faults.append(f"undefined symbol {s}: in no platform library it needs")
    return faults, lib.undefined


def auditMachO(lib, opts):
    faults = []
    if lib.type != 6:
        faults.append("not a dynamic library (MH_DYLIB)")
    if lib.cpu != 0x0100000C:
        faults.append("not arm64")
    if lib.builds != [(PLATFORMS[opts.platform], MIN_IOS)]:
        faults.append(f"built for {lib.builds} (platform, minos), not {opts.platform} 15.0")
    if not (lib.name or "").startswith("@rpath/"):
        faults.append(f"install name {lib.name}, not under @rpath/")
    if not lib.flags & 0x80:
        faults.append("a flat namespace: no undefined symbol is bound to a library")
    for s, ordinal in sorted(lib.undefined.items()):
        if not 1 <= ordinal <= len(lib.needed):
            faults.append(f"undefined symbol {cName(s)}: bound to no library it needs")
    return faults, set(map(cName, lib.undefined))


def audit(opts):
    with open(opts.library, "rb") as f:
        data = f.read()
    if opts.platform.startswith("android"):
        if not opts.platform_libs:
            raise Bad("--platform-libs is missing")
        lib = Elf(data)
        faults, undefined = auditElf(lib, opts)
        allowed, defined = ANDROID_NEEDED, lib.defined
    else:
        lib = MachO(data)
        faults, undefined = auditMachO(lib, opts)
        allowed, defined = IOS_NEEDED, set(map(cName, lib.defined))
    for name in lib.needed:
        if name not in allowed and name not in opts.allow_needed:
            faults.append(f"needs {name}")
    for s in sorted(undefined):
        if any(fnmatch.fnmatchcase(s, p) for p in opts.refuse):
            faults.append(f"refused symbol {s}")
    expected = exportsOf(opts.exports) | set(opts.allow_export)
    faults += [f"exports {s}, which is not on the list" for s in sorted(defined - expected)]
    faults += [f"does not export {s}" for s in sorted(expected - defined)]
    return faults, (len(defined), len(undefined), lib.needed)


def main():
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("--platform", required=True, choices=PLATFORMS)
    p.add_argument("--exports", required=True, help="the library's .exports or .map file")
    p.add_argument("--platform-libs", help="Android: the directory of the NDK's stub libraries")
    for option, text in [
        ("--allow-needed", "a library it may need beyond the platform's"),
        ("--allow-export", "a symbol it exports beyond the list"),
        ("--allow-undefined", "Android: a symbol no platform library defines"),
        ("--refuse", "a pattern no undefined symbol may match"),
    ]:
        p.add_argument(option, action="append", default=[], metavar="NAME", help=text)
    p.add_argument("library")
    opts = p.parse_args()
    try:
        faults, (exported, undefined, needed) = audit(opts)
    except (Bad, OSError, struct.error, ValueError, IndexError, KeyError) as e:
        faults = [f"{type(e).__name__}: {e}"]
    for fault in faults:
        print(f"{opts.library}: {fault}", file=sys.stderr)
    if faults:
        return 1
    print(
        f"{opts.library}: {opts.platform}: {exported} exported and {undefined} undefined symbols;"
        f" needs {', '.join(needed) or 'nothing'}"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
