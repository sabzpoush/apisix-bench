#!/usr/bin/env python3
"""Workstation helper: packs a folder into the encrypted Actions secrets <PREFIX>_1..n of this repo.

  python dev/put-edge-secret.py PIE_EDGE <folder> [exclude-suffix ...]

Prints sizes only. Uses the github.com credential stored in git. Needs PyNaCl.
"""
import base64, io, json, lzma, os, subprocess, sys, tarfile, urllib.request
from nacl import public

REPO = "sabzpoush/apisix-bench"
prefix, folder, excl = sys.argv[1], sys.argv[2], tuple(sys.argv[3:])
cred = subprocess.run(["git", "credential", "fill"], input="protocol=https\nhost=github.com\n\n", capture_output=True, text=True).stdout
token = dict(l.split("=", 1) for l in cred.strip().splitlines())["password"]


def api(method, path, body=None):
    r = urllib.request.Request(f"https://api.github.com/repos/{REPO}/{path}", method=method,
                               data=json.dumps(body).encode() if body else None,
                               headers={"Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json"})
    raw = urllib.request.urlopen(r, timeout=60).read()
    return json.loads(raw) if raw else None


buf = io.BytesIO()
with tarfile.open(fileobj=buf, mode="w") as t:
    for root, _, files in os.walk(folder):
        for f in sorted(files):
            if excl and f.endswith(excl):
                continue
            p = os.path.join(root, f)
            i = t.gettarinfo(p, os.path.relpath(p, folder).replace(os.sep, "/"))
            i.mode = 0o755 if f.endswith((".sh", ".py")) or f == "docker" else 0o644
            i.uid = i.gid = 0
            i.uname = i.gname = ""
            data = open(p, "rb").read()
            if b"PRIVATE KEY-----\n" in data:
                sys.exit(f"refusing: {p} looks like a private key")
            t.addfile(i, io.BytesIO(data))
blob = base64.b64encode(lzma.compress(buf.getvalue(), preset=9 | lzma.PRESET_EXTREME)).decode()
chunks = [blob[i:i + 45000] for i in range(0, len(blob), 45000)]
assert len(chunks) <= 9, "too big: exclude more files"
key = api("GET", "actions/secrets/public-key")
box = public.SealedBox(public.PublicKey(base64.b64decode(key["key"])))
old = [s["name"] for s in api("GET", "actions/secrets?per_page=100")["secrets"] if s["name"].startswith(prefix + "_")]
for n, c in enumerate(chunks, 1):
    api("PUT", f"actions/secrets/{prefix}_{n}", {"key_id": key["key_id"], "encrypted_value": base64.b64encode(box.encrypt(c.encode())).decode()})
for s in old:
    if int(s.rsplit("_", 1)[1]) > len(chunks):
        api("DELETE", f"actions/secrets/{s}")
print(f"{prefix}: {len(blob)} characters in {len(chunks)} secrets")
