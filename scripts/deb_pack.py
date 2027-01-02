import sys, os, tarfile, io
stage, out = sys.argv[1], sys.argv[2]

# 手机 dpkg 不认 PAX 扩展头（type 'x'，Python tarfile 默认格式，
# 小数 mtime 就会触发），必须用 ustar 并清掉 pax_headers、mtime 取整。
def clean(ti):
    ti.uid = 0
    ti.gid = 0
    ti.uname = 'root'
    ti.gname = 'wheel'
    ti.mtime = int(ti.mtime)
    ti.pax_headers = {}
    return ti

def make_tar(src, arc_prefix, exclude=None):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode='w:xz', preset=9, format=tarfile.USTAR_FORMAT) as tf:
        for root, dirs, files in os.walk(src):
            dirs.sort()
            for name in sorted(dirs + files):
                full = os.path.join(root, name)
                rel = os.path.relpath(full, src)
                if exclude and (rel == exclude or rel.startswith(exclude + '/')):
                    continue
                arc = os.path.join(arc_prefix, rel) if arc_prefix else rel
                ti = clean(tf.gettarinfo(full, arc))
                if ti.isfile():
                    with open(full, 'rb') as f:
                        tf.addfile(ti, f)
                else:
                    tf.addfile(ti)
    return buf.getvalue()

# control tar: ./control etc from DEBIAN
ctrl = io.BytesIO()
with tarfile.open(fileobj=ctrl, mode='w:xz', preset=9, format=tarfile.USTAR_FORMAT) as tf:
    debdir = os.path.join(stage, 'DEBIAN')
    for name in sorted(os.listdir(debdir)):
        full = os.path.join(debdir, name)
        ti = clean(tf.gettarinfo(full, './' + name))
        with open(full, 'rb') as f:
            tf.addfile(ti, f)

# control 必须有 Maintainer，否则 dpkg 警告 missing 'Maintainer' field
with open(os.path.join(stage, 'DEBIAN', 'control'), encoding='utf-8') as f:
    control = f.read()
assert any(line.startswith('Maintainer:') and line.split(':', 1)[1].strip()
           for line in control.splitlines()), 'control 缺 Maintainer 字段'
assert '\n\n' not in control.strip(), 'control 有空行'

data = make_tar(stage, '.', exclude='DEBIAN')
members = [('debian-binary', b'2.0\n'), ('control.tar.xz', ctrl.getvalue()), ('data.tar.xz', data)]

# 自检：tar 里不许出现 PAX 扩展头（typeflag 'x' / 'g'）
import lzma
for name, body in members[1:]:
    raw = lzma.decompress(body)
    i = 0
    while i + 512 <= len(raw):
        blk = raw[i:i + 512]
        if not blk.strip(b'\0'):
            break
        assert blk[156:157] not in (b'x', b'g'), f'{name} 含 PAX 扩展头'
        size = int((blk[124:136].split(b'\0')[0].strip() or b'0'), 8)
        i += 512 + ((size + 511) // 512) * 512

with open(out, 'wb') as f:
    f.write(b'!<arch>\n')
    for name, body in members:
        hdr = name.encode().ljust(16, b' ') + b'0'.ljust(12, b' ') + b'0'.ljust(6, b' ') + b'0'.ljust(6, b' ') + b'100644'.ljust(8, b' ') + str(len(body)).encode().ljust(10, b' ') + b'`\n'
        f.write(hdr)
        f.write(body)
        if len(body) % 2:
            f.write(b'\n')
