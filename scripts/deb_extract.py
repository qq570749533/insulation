import sys, tarfile, io, os
deb, dest = sys.argv[1], sys.argv[2]
data=open(deb,'rb').read(); assert data[:8]==b'!<arch>\n'
off=8; os.makedirs(dest,exist_ok=True)
while off+60<=len(data):
    hdr=data[off:off+60]; name=hdr[:16].decode().strip().rstrip('/'); size=int(hdr[48:58]); body=data[off+60:off+60+size]
    if name.startswith('data.tar'):
        tarfile.open(fileobj=io.BytesIO(body)).extractall(dest)
    off+=60+size+(size%2)
