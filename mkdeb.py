#!/usr/bin/env python3
"""Minimal dpkg-deb replacement: mkdeb.py <stage dir with DEBIAN/> <out.deb>."""
import io, os, sys, tarfile, time

def tar_gz(root, skip_debian):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz", format=tarfile.GNU_FORMAT) as tf:
        def add(path, arc):
            ti = tf.gettarinfo(path, arc)
            ti.uid = ti.gid = 0
            ti.uname, ti.gname = "root", "wheel"
            if ti.isdir():
                ti.mode = 0o755
            elif os.access(path, os.X_OK) or path.endswith(".dylib"):
                ti.mode = 0o755
            else:
                ti.mode = 0o644
            if ti.isreg():
                with open(path, "rb") as f:
                    tf.addfile(ti, f)
            else:
                tf.addfile(ti)
        add(root, ".")
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames.sort()
            rel = os.path.relpath(dirpath, root)
            if skip_debian and (rel == "DEBIAN" or rel.startswith("DEBIAN" + os.sep)):
                dirnames[:] = []
                continue
            for d in dirnames:
                if skip_debian and rel == "." and d == "DEBIAN":
                    continue
                add(os.path.join(dirpath, d), "./" + os.path.normpath(os.path.join(rel, d)))
            for f in sorted(filenames):
                if f.startswith("._") or f == ".DS_Store":
                    continue
                add(os.path.join(dirpath, f), "./" + os.path.normpath(os.path.join(rel, f)))
    return buf.getvalue()

def ar_member(name, data):
    hdr = f"{name:<16}{int(time.time()):<12}{0:<6}{0:<6}{'100644':<8}{len(data):<10}`\n"
    assert len(hdr) == 60
    out = hdr.encode() + data
    if len(data) % 2:
        out += b"\n"
    return out

stage, out = sys.argv[1], sys.argv[2]
control = tar_gz(os.path.join(stage, "DEBIAN"), skip_debian=False)
data = tar_gz(stage, skip_debian=True)
with open(out, "wb") as f:
    f.write(b"!<arch>\n")
    f.write(ar_member("debian-binary", b"2.0\n"))
    f.write(ar_member("control.tar.gz", control))
    f.write(ar_member("data.tar.gz", data))
