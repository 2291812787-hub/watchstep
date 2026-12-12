#!/usr/bin/env python3
"""把一组描述文件打成 tar.gz → base64 → 用仓库公钥加密 → 写进 GitHub secret。

用法：set_secret.py <repo> <secret_name> <file_or_dir> [...]
"""
import base64, json, os, sys, tarfile, io, urllib.request

TOKEN = open("/var/minis/shared/keys/gh_token").read().strip()


def api(path, data=None, method="GET"):
    req = urllib.request.Request("https://api.github.com" + path, data=data, method=method)
    req.add_header("Authorization", "Bearer " + TOKEN)
    req.add_header("Accept", "application/vnd.github+json")
    if data:
        req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=60) as r:
        raw = r.read()
        return json.loads(raw) if raw else {}


def main():
    repo, name = sys.argv[1], sys.argv[2]
    paths = sys.argv[3:]
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as t:
        for p in paths:
            if os.path.isdir(p):
                for f in sorted(os.listdir(p)):
                    t.add(os.path.join(p, f), arcname=f)
            else:
                t.add(p, arcname=os.path.basename(p))
    plain = base64.b64encode(buf.getvalue())
    pk = api(f"/repos/{repo}/actions/secrets/public-key")
    from nacl import public
    box = public.SealedBox(public.PublicKey(base64.b64decode(pk["key"])))
    enc = base64.b64encode(box.encrypt(plain)).decode()
    api(f"/repos/{repo}/actions/secrets/{name}", json.dumps({"encrypted_value": enc, "key_id": pk["key_id"]}).encode(), "PUT")
    print("secret set:", name, len(plain), "b64 bytes ->", repo)


if __name__ == "__main__":
    main()