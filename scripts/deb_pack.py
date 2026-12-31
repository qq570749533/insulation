import sys, os, tarfile, io
stage, out = sys.argv[1], sys.argv[2]
def make_tar(src, arc_prefix, exclude=None):
    buf=io.BytesIO()
    with tarfile.open(fileobj=buf, mode='w:xz') as tf:
        for root,dirs,files in os.walk(src):
            dirs.sort()
            for name in sorted(dirs+files):
                full=os.path.join(root,name); rel=os.path.relpath(full,src)
                if exclude and (rel==exclude or rel.startswith(exclude+'/')): continue
                arc=os.path.join(arc_prefix,rel) if arc_prefix else rel
                ti=tf.gettarinfo(full,arc); ti.uid=0; ti.gid=0; ti.uname='root'; ti.gname='wheel'
                if ti.isfile():
                    with open(full,'rb') as f: tf.addfile(ti,f)
                else: tf.addfile(ti)
    return buf.getvalue()
# control tar: ./control etc from DEBIAN
ctrl=io.BytesIO()
with tarfile.open(fileobj=ctrl,mode='w:xz') as tf:
    debdir=os.path.join(stage,'DEBIAN')
    for name in sorted(os.listdir(debdir)):
        full=os.path.join(debdir,name); ti=tf.gettarinfo(full,'./'+name); ti.uid=0;ti.gid=0;ti.uname='root';ti.gname='wheel'
        with open(full,'rb') as f: tf.addfile(ti,f)
data=make_tar(stage,'.',exclude='DEBIAN')
members=[('debian-binary',b'2.0\n'),('control.tar.xz',ctrl.getvalue()),('data.tar.xz',data)]
with open(out,'wb') as f:
    f.write(b'!<arch>\n')
    for name,body in members:
        hdr=name.encode().ljust(16,b' ')+b'0'.ljust(12,b' ')+b'0'.ljust(6,b' ')+b'0'.ljust(6,b' ')+b'100644'.ljust(8,b' ')+str(len(body)).encode().ljust(10,b' ')+b'`\n'
        f.write(hdr); f.write(body)
        if len(body)%2: f.write(b'\n')
