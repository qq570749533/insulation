#!/usr/bin/env python3
"""Offline dyld chained-fixup simulation for arm64e Mach-O slices.

Parses LC_DYLD_CHAINED_FIXUPS, walks every chain, classifies each fixup
(rebase / auth-rebase / bind / auth-bind), then checks every ObjC class in
__objc_classlist: isa/superclass/cache/vtable/data pointers after fixup
application must resolve inside the image (data -> class_ro with readable
name), or be a bind to an external class.

Usage: verify_fixups.py <macho-or-fat> [...]
Exit code 1 if any class data pointer is broken.
"""
import struct, sys

LC_SEGMENT_64 = 0x19
LC_DYLD_CHAINED_FIXUPS = 0x80000034
LC_DYLD_INFO_ONLY = 0x80000022
LC_DYLD_EXPORTS_TRIE = 0x80000033
FAT_MAGIC = 0xCAFEBABE
MH_MAGIC_64 = 0xFEEDFACF
DYLD_CHAINED_PTR_START_NONE = 0xFFFF
DYLD_CHAINED_PTR_START_MULTI = 0x8000
DYLD_CHAINED_PTR_START_LAST = 0x8000

def slices(data):
    magic = struct.unpack_from(">I", data, 0)[0]
    if magic == FAT_MAGIC:
        n = struct.unpack_from(">I", data, 4)[0]
        out = []
        for i in range(n):
            cpu, sub, off, size, align = struct.unpack_from(">IIIII", data, 8 + i * 20)
            out.append((cpu, sub, data[off:off + size]))
        return out
    return [(None, None, data)]

class MachO:
    def __init__(self, data):
        self.data = data
        (self.magic, self.cputype, self.cpusub, self.filetype,
         self.ncmds, self.sizeofcmds, self.flags, self.reserved) = struct.unpack_from("<IIIIIIII", data, 0)
        self.segments = []   # dicts
        self.sections = []   # dicts
        self.chained = None  # (off, size)
        self.dyld_info = None
        self.exports_trie = None
        off = 32
        for _ in range(self.ncmds):
            cmd, cmdsize = struct.unpack_from("<II", data, off)
            if cmd == LC_SEGMENT_64:
                name = data[off+8:off+24].split(b"\0")[0].decode()
                vmaddr, vmsize, fileoff, filesize, maxprot, initprot, nsects, sflags = \
                    struct.unpack_from("<QQQQIIII", data, off + 24)
                seg = dict(name=name, vmaddr=vmaddr, vmsize=vmsize, fileoff=fileoff,
                           filesize=filesize, nsects=nsects)
                self.segments.append(seg)
                soff = off + 72
                for _ in range(nsects):
                    sname = data[soff:soff+16].split(b"\0")[0].decode()
                    segname = data[soff+16:soff+32].split(b"\0")[0].decode()
                    addr, size, offset, align, reloff, nreloc, sflags2, r1, r2, r3 = \
                        struct.unpack_from("<QQIIIIIIII", data, soff + 32)
                    self.sections.append(dict(name=sname, seg=segname, addr=addr, size=size,
                                              offset=offset, flags=sflags2))
                    soff += 80
            elif cmd == LC_DYLD_CHAINED_FIXUPS:
                self.chained = struct.unpack_from("<II", data, off + 8)
            elif cmd == LC_DYLD_INFO_ONLY:
                self.dyld_info = struct.unpack_from("<IIIIIIIIII", data, off + 8)
            elif cmd == LC_DYLD_EXPORTS_TRIE:
                self.exports_trie = struct.unpack_from("<II", data, off + 8)
            off += cmdsize

    def vm_to_off(self, vmaddr):
        for s in self.segments:
            if s["vmaddr"] <= vmaddr < s["vmaddr"] + s["filesize"]:
                return s["fileoff"] + (vmaddr - s["vmaddr"])
        return None

    def read64_vm(self, vmaddr):
        o = self.vm_to_off(vmaddr)
        if o is None: return None
        return struct.unpack_from("<Q", self.data, o)[0]

    def cstr_vm(self, vmaddr):
        o = self.vm_to_off(vmaddr)
        if o is None: return None
        end = self.data.find(b"\0", o)
        try:
            return self.data[o:end].decode()
        except UnicodeDecodeError:
            return repr(self.data[o:end])

    def section(self, name):
        for s in self.sections:
            if s["name"] == name:
                return s
        return None

    def parse_chained(self):
        """Return dict vmaddr -> fixup dict, plus header info."""
        fixups = {}
        info = {}
        if not self.chained:
            return fixups, info
        off, size = self.chained
        (version, starts_off, imports_off, symbols_off,
         imports_count, imports_format, symbols_format) = struct.unpack_from("<IIIIIII", self.data, off)
        info = dict(version=version, imports_count=imports_count,
                    imports_format=imports_format, symbols_format=symbols_format)
        # imports: dyld_chained_import { lib:8, weak:1, reserved:7, name_offset:23, reserved2:1 }? (32-bit)
        imports = []
        for i in range(imports_count):
            raw = struct.unpack_from("<I", self.data, off + imports_off + i * 4)[0]
            name_off = (raw >> 9) & 0x7FFFFF
            s_off = off + symbols_off + name_off
            end = self.data.find(b"\0", s_off)
            imports.append(self.data[s_off:end].decode(errors="replace"))
        info["imports"] = imports
        starts_base = off + starts_off
        seg_count = struct.unpack_from("<I", self.data, starts_base)[0]
        seg_offsets = struct.unpack_from("<%dI" % seg_count, self.data, starts_base + 4)
        for seg_idx, seg_off in enumerate(seg_offsets):
            if seg_off == 0:
                continue
            sb = starts_base + seg_off
            (ssize, page_size, pointer_format, segment_offset,
             max_valid_pointer, page_count) = struct.unpack_from("<IHHQIH", self.data, sb)
            page_starts = struct.unpack_from("<%dH" % page_count, self.data, sb + 22)
            seg = self.segments[seg_idx]
            info.setdefault("seg_formats", []).append(
                (seg["name"], pointer_format, page_size, segment_offset))
            for page_idx, start in enumerate(page_starts):
                if start == DYLD_CHAINED_PTR_START_NONE:
                    continue
                starts = [start]
                if start == DYLD_CHAINED_PTR_START_MULTI:
                    # overflow chain starts follow page_start array
                    ov = sb + 22 + page_count * 2
                    starts = []
                    j = 0
                    while True:
                        v = struct.unpack_from("<H", self.data, ov + j * 2)[0]
                        j += 1
                        if v & DYLD_CHAINED_PTR_START_LAST:
                            starts.append(v & ~DYLD_CHAINED_PTR_START_LAST)
                            break
                        starts.append(v)
                for st in starts:
                    vmaddr = seg["vmaddr"] + page_idx * page_size + st
                    while True:
                        raw = self.read64_vm(vmaddr)
                        if raw is None:
                            break
                        bind = (raw >> 63) & 1 if False else None
                        # arm64e format: bit63 auth, bit62 bind, bits51..61 next
                        auth = (raw >> 63) & 1
                        bind = (raw >> 62) & 1
                        nxt = (raw >> 51) & 0x7FF
                        fx = dict(vmaddr=vmaddr, raw=raw, auth=auth, bind=bind,
                                  pointer_format=pointer_format)
                        if bind:
                            if auth:
                                fx["kind"] = "auth-bind"
                                fx["ordinal"] = raw & 0xFFFF
                                fx["diversity"] = (raw >> 32) & 0xFFFF
                                fx["addrDiv"] = (raw >> 48) & 1
                                fx["key"] = (raw >> 49) & 3
                            else:
                                fx["kind"] = "bind"
                                fx["ordinal"] = raw & 0xFFFF
                                addend = (raw >> 32) & 0x7FFFF
                                if addend & 0x40000:
                                    addend -= 0x80000
                                fx["addend"] = addend
                            if fx["ordinal"] < len(imports):
                                fx["symbol"] = imports[fx["ordinal"]]
                        else:
                            if auth:
                                fx["kind"] = "auth-rebase"
                                fx["target"] = raw & 0xFFFFFFFF
                                fx["diversity"] = (raw >> 32) & 0xFFFF
                                fx["addrDiv"] = (raw >> 48) & 1
                                fx["key"] = (raw >> 49) & 3
                            else:
                                fx["kind"] = "rebase"
                                fx["target"] = (raw & ((1 << 43) - 1)) | (((raw >> 43) & 0xFF) << 56)
                        fx['chain'] = (seg['name'], page_idx)
                        fx['order'] = len(fixups)
                        fixups[vmaddr] = fx
                        if nxt == 0:
                            break
                        vmaddr += nxt * (4 if pointer_format in (7,10) else 8)
        return fixups, info

def describe_fx(fx):
    if fx is None:
        return "NO-FIXUP"
    k = fx["kind"]
    if k == "rebase":
        return "rebase -> %#x" % fx["target"]
    if k == "auth-rebase":
        return "auth-rebase -> %#x div=%#06x addrDiv=%d key=%d" % (
            fx["target"], fx["diversity"], fx["addrDiv"], fx["key"])
    if k == "bind":
        return "bind %s +%d" % (fx.get("symbol", "?"), fx.get("addend", 0))
    return "auth-bind %s div=%#06x addrDiv=%d key=%d" % (
        fx.get("symbol", "?"), fx.get("diversity", 0), fx.get("addrDiv", 0), fx.get("key", 0))

def audit_pointers(m, fixups, info):
    """Check pointer classes allemande-style conversion historically missed.

    Model (arm64e new ABI, iOS 16 libobjc/dyld):
    - isa pointers stored in static objects (cfstring, global block) must be
      auth-bind/auth-rebase key=2 (DA) addrDiv=1 diversity=0x6ae1, because
      objc_msgSend authenticates isa with discriminator
      (isa-slot address | 0x6ae1<<48).
    - A stack block's isa is loaded plain from __got and must be signed in
      code with pacda using the same discriminator before being stored;
      old-ABI clang stored it plain, so sending any message to the block
      (e.g. copyWithZone: from a copy property setter) traps in msgSend.
      Detect: references __NSConcreteStackBlock but __text has no
      movk #0x6ae1,lsl#48 + pacda sequence.
    - selrefs/classrefs/superrefs/ivar/protolist/catlist entries must have
      a fixup of a sane kind (rebase internal / bind external), never an
      auth pointer libobjc would authenticate with a mismatched diversity.
    """
    from collections import Counter
    bad = 0
    by_symbol = {}
    for f in fixups.values():
        if f.get("symbol"):
            by_symbol.setdefault(f["symbol"], []).append(f)
    for sym in ("__NSConcreteGlobalBlock", "___CFConstantStringClassReference"):
        for f in by_symbol.get(sym, []):
            ok = (f["kind"] == "auth-bind" and f.get("diversity") == 0x6AE1
                  and f.get("addrDiv") == 1 and f.get("key") == 2)
            if not ok:
                print("   !! %s @%#x is %s, expected auth-bind div=0x6ae1 addrDiv=1 key=2"
                      " (static isa would fail msgSend authentication)"
                      % (sym, f["vmaddr"], describe_fx(f)))
                bad += 1
    if "__NSConcreteStackBlock" in by_symbol:
        text = m.section("__text")
        pacda = movk = 0
        if text:
            raw = m.data[text["offset"]:text["offset"] + text["size"]]
            for i in range(0, len(raw) - 3, 4):
                insn = struct.unpack_from("<I", raw, i)[0]
                if insn & 0xFFFFFC00 == 0xDAC10800:  # pacda Rd, Rn
                    pacda += 1
                if (insn & 0xFF800000) == 0xF2800000 and ((insn >> 21) & 3) == 3 and ((insn >> 5) & 0xFFFF) == 0x6AE1:  # movk xN, #0x6ae1, lsl #48
                    movk += 1
        print("   stack-block isa signing in code: pacda=%d movk#0x6ae1=%d" % (pacda, movk))
        if pacda == 0 or movk == 0:
            print("   !! __NSConcreteStackBlock referenced but no pacda isa signing:"
                  " stack block isa stored plain -> msgSend to block traps (SIGBUS ptrauth)")
            bad += 1
    for secname in ("__objc_selrefs", "__objc_classrefs", "__objc_superrefs",
                    "__objc_ivar", "__objc_protolist", "__objc_catlist",
                    "__objc_nlcatlist", "__objc_classlist", "__objc_nlclslist",
                    "__cfstring", "__const", "__got", "__auth_got", "__data"):
        s = m.sections and [x for x in m.sections if x["name"] == secname]
        for sec in s or []:
            kinds = Counter()
            for vm in range(sec["addr"], sec["addr"] + sec["size"] - 7, 8):
                f = fixups.get(vm)
                kinds[f["kind"] if f else "none"] += 1
            print("   %-20s %s" % (secname, dict(kinds)))
    # category / protocol struct fields
    for secname, fields in (("__objc_catlist", ["name", "cls", "instMethods", "classMethods", "protocols"]),
                            ("__objc_protolist", ["isa", "name", "protocols", "instMethods", "classMethods"])):
        sec = m.section(secname)
        if not sec:
            continue
        for i in range(sec["size"] // 8):
            f = fixups.get(sec["addr"] + i * 8)
            if not f or f["kind"] not in ("rebase", "auth-rebase"):
                continue
            base = f["target"]
            desc = []
            for j, fname in enumerate(fields):
                ff = fixups.get(base + j * 8)
                desc.append("%s:%s" % (fname, describe_fx(ff)))
            print("   %s[%d] @%#x %s" % (secname, i, base, " ".join(desc)))
    return bad


def check(path):
    data = open(path, "rb").read()
    bad = 0
    for cpu, sub, sdata in slices(data):
        m = MachO(sdata)
        arch = {0x0100000C: "arm64"}.get(m.cputype, hex(m.cputype))
        if m.cpusub & 0xFF == 2:
            arch += "e"
        print("== %s [%s cpusub=%#x filetype=%d chained=%s dyld_info=%s exports_trie=%s]" % (
            path, arch, m.cpusub, m.filetype, bool(m.chained), bool(m.dyld_info),
            bool(m.exports_trie)))
        fixups, info = m.parse_chained()
        from collections import Counter
        print("   fixups:", dict(Counter(f["kind"] for f in fixups.values())),
              "seg_formats:", info.get("seg_formats"))
        if not m.chained:
            print("   classic dyld_info (arm64): chained-fixup check N/A")
            continue
        # invalid bind ordinals: dyld cannot resolve these; chain aborts there
        bad_binds = [f for f in fixups.values() if f["bind"] and f.get("ordinal",0) >= info.get("imports_count",0)]
        for f in bad_binds:
            print("   !! INVALID BIND @%#x %s ordinal=%#x imports=%d chain=%s order=%d" % (
                f["vmaddr"], f["kind"], f["ordinal"], info.get("imports_count",0), f.get("chain"), f.get("order")))
            bad += 1
        # simulate dyld: apply chain in walk order; an invalid bind aborts
        # the remainder of that page chain (later fixups stay raw).
        aborted = set()
        applied = set()
        for f in sorted(fixups.values(), key=lambda x: x["order"]):
            if f["chain"] in aborted:
                continue
            if f["bind"] and f.get("ordinal",0) >= info.get("imports_count",0):
                aborted.add(f["chain"])
                continue
            applied.add(f["vmaddr"])
        bad += audit_pointers(m, fixups, info)
        cl = m.section("__objc_classlist")
        if not cl:
            print("   no __objc_classlist")
            continue
        n = cl["size"] // 8
        for i in range(n):
            entry_vm = cl["addr"] + i * 8
            entry_fx = fixups.get(entry_vm)
            # class vmaddr after fixup
            if entry_fx and entry_fx["kind"] in ("rebase", "auth-rebase"):
                cls_vm = entry_fx["target"]
            else:
                cls_vm = m.read64_vm(entry_vm) & ((1 << 43) - 1)
            fields = {}
            for fname, foff in [("isa", 0), ("superclass", 8), ("cache", 16),
                                ("vtable", 24), ("data", 32)]:
                fvm = cls_vm + foff
                fx = fixups.get(fvm)
                fields[fname] = (fvm, fx, m.read64_vm(fvm))
            # resolve name via data -> ro -> name (ro+24)
            name = "?"
            data_fx = fields["data"][1]
            ro_vm = None
            if data_fx and data_fx["kind"] in ("rebase", "auth-rebase"):
                ro_vm = data_fx["target"] & ~7
                name_ptr_fx = fixups.get(ro_vm + 24)
                if name_ptr_fx and name_ptr_fx["kind"] in ("rebase", "auth-rebase"):
                    name = m.cstr_vm(name_ptr_fx["target"]) or "?"
                else:
                    raw_name = m.read64_vm(ro_vm + 24)
                    name = (m.cstr_vm(raw_name & ((1 << 43) - 1)) if raw_name else None) or "?"
            print("   class[%d] @%#x entry:%s name=%s" % (i, cls_vm, describe_fx(entry_fx), name))
            for fname in ("isa", "superclass", "cache", "vtable", "data"):
                fvm, fx, raw = fields[fname]
                print("      %-10s @%#x raw=%#018x %s" % (fname, fvm, raw or 0, describe_fx(fx)))
            # verdict on data
            if data_fx is not None and fields["data"][0] not in applied:
                print("      !! data fixup NOT APPLIED in dyld simulation (chain aborted earlier) -> runtime data = bare offset %#x" % (data_fx.get("target",0) & ~7))
                bad += 1
            if data_fx is None:
                print("      !! data pointer has NO chained fixup -> stays raw %#x at runtime" % (fields["data"][2] or 0))
                bad += 1
            elif data_fx["kind"] == "auth-rebase":
                # auth-rebase target is runtime offset; libobjc must authenticate.
                # If diversity/key do not match what libobjc expects for class
                # data (key=DA? diversity=...), authentication yields garbage.
                print("      data is auth-rebase div=%#06x addrDiv=%d key=%d" % (
                    data_fx["diversity"], data_fx["addrDiv"], data_fx["key"]))
            elif data_fx["kind"] == "rebase":
                if m.vm_to_off(data_fx["target"] & ~7) is None:
                    print("      !! data rebase target outside image")
                    bad += 1
        # also non-lazy classlist
        for secname in ("__objc_nlclslist", "__objc_catlist", "__objc_nlcatlist"):
            s = m.section(secname)
            if s:
                print("   %s: %d entries" % (secname, s["size"] // 8))
    return bad

if __name__ == "__main__":
    total_bad = 0
    for p in sys.argv[1:]:
        total_bad += check(p)
    print("BAD:", total_bad)
    sys.exit(1 if total_bad else 0)
