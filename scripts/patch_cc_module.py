#!/usr/bin/env python3
"""在构建期改写原包 InsulationCC 控制中心模块的两处显示文案/配色。

源码不改动模块的任何执行逻辑，只精确替换三处只读数据：
  1. 弹窗标题 CFString @"Insulation" -> @"解除温控"（UTF-16LE，CFString 描述符同步切到 Unicode）
  2. 低电量状态图标配色 selector systemOrangeColor -> systemBlueColor
  3. 保持 arm64 / arm64e 两个切片同步，原包其它字节不变

用法：python3 scripts/patch_cc_module.py <path/to/InsulationCC>
"""
import struct
import sys

ORIGINAL_TITLE = "Insulation"
NEW_TITLE = "解除温控"
ORIGINAL_SELECTOR = b"systemOrangeColor\x00"
NEW_SELECTOR = b"systemBlueColor\x00\x00\x00"
UNICODE_CFSTRING_KIND = 0x7D0


def parse_sections(slice_data):
    """返回 {(seg, sect): (addr, size, fileoff)} 与切片内 Mach-O 头位置。"""
    assert slice_data[:4] == b"\xcf\xfa\xed\xfe", "期望 64 位小端 Mach-O"
    ncmds = struct.unpack_from("<I", slice_data, 16)[0]
    pos = 32
    sections = {}
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", slice_data, pos)
        if cmd == 0x19:  # LC_SEGMENT_64
            nsec = struct.unpack_from("<I", slice_data, pos + 64)[0]
            for j in range(nsec):
                s = pos + 72 + j * 80
                sect = slice_data[s:s + 16].rstrip(b"\0").decode("ascii", "ignore")
                seg = slice_data[s + 16:s + 32].rstrip(b"\0").decode("ascii", "ignore")
                addr, size = struct.unpack_from("<QQ", slice_data, s + 32)
                off = struct.unpack_from("<I", slice_data, s + 48)[0]
                sections[(seg, sect)] = (addr, size, off)
        pos += cmdsize
    return sections


def patch_slice(data, offset, size, label):
    buf = bytearray(data[offset:offset + size])
    secs = parse_sections(buf)
    changes = []

    # 1) 弹窗标题：@"Insulation"（ASCII CFString）-> @"解除温控"（Unicode CFString）
    cs_addr, cs_size, cs_off = secs[("__TEXT", "__cstring")]
    cf_addr, cf_size, cf_off = secs[("__DATA_CONST", "__cfstring")]
    old_title = ORIGINAL_TITLE.encode("ascii") + b"\0"
    new_title = NEW_TITLE.encode("utf-16le") + b"\0\0"
    assert len(new_title) <= len(old_title), "新标题 UTF-16LE 超出原字符串空间"
    title_addr = None
    pos = buf.find(old_title, cs_off, cs_off + cs_size)
    if pos >= 0:
        title_addr = cs_addr + (pos - cs_off)
        buf[pos:pos + len(old_title)] = new_title.ljust(len(old_title), b"\0")
        changes.append(f"title @{hex(pos)}")
    else:
        # 幂等：已替换过则核对 Unicode 字节确实在位
        assert buf.find(new_title, cs_off, cs_off + cs_size) >= 0, "找不到原弹窗标题"

    # 2) 同步 CFString 描述符：kind 切到 Unicode，length 改为 UTF-16 码元数
    for j in range(cf_size // 32):
        e = cf_off + j * 32
        _isa, _kind, ptr, length = struct.unpack_from("<QQQQ", buf, e)
        data_addr = ptr & 0xFFFFFFFF
        if title_addr is not None and data_addr == title_addr and length == len(ORIGINAL_TITLE):
            struct.pack_into("<Q", buf, e + 8, UNICODE_CFSTRING_KIND)
            struct.pack_into("<Q", buf, e + 24, len(NEW_TITLE))
            changes.append(f"cfstring @{hex(e)}")
            break
    else:
        assert title_addr is None, "找不到标题对应的 CFString 描述符"

    # 3) 低电量模块图标配色：systemOrangeColor -> systemBlueColor
    mn_addr, mn_size, mn_off = secs[("__TEXT", "__objc_methname")]
    assert len(NEW_SELECTOR) <= len(ORIGINAL_SELECTOR), "新 selector 超出原空间"
    pos = buf.find(ORIGINAL_SELECTOR, mn_off, mn_off + mn_size)
    if pos >= 0:
        buf[pos:pos + len(ORIGINAL_SELECTOR)] = NEW_SELECTOR.ljust(len(ORIGINAL_SELECTOR), b"\0")
        changes.append(f"selector @{hex(pos)}")
    else:
        assert buf.find(NEW_SELECTOR, mn_off, mn_off + mn_size) >= 0, "找不到 systemOrangeColor"

    data[offset:offset + size] = buf
    print(f"  [{label}] {', '.join(changes) or 'already patched'}")


def main(path):
    data = bytearray(open(path, "rb").read())
    if data[:4] == b"\xca\xfe\xba\xbe":  # FAT_MAGIC
        nfat = struct.unpack_from(">I", data, 4)[0]
        for i in range(nfat):
            cputype, cpusub, off, size, _align = struct.unpack_from(">IIIII", data, 8 + i * 20)
            assert cputype == 0x0100000C, f"非 arm64 切片: {hex(cputype)}"
            patch_slice(data, off, size, hex(cpusub))
    else:
        patch_slice(data, 0, len(data), "thin")
    open(path, "wb").write(data)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("用法: patch_cc_module.py <InsulationCC>")
    main(sys.argv[1])
