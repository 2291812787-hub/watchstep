#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""上传后自动把 build 挂进「内部测试」组。

为什么需要这一步：xcrun altool 上传成功只代表包进了 Apple，
**不会自动分发给任何测试组**。之前 build 1214 就是这么"上传成功但收不到"的。

用法：
  python3 attach_beta.py --build 1214
  python3 attach_beta.py --build 1214 --group-name 内部测试 --wait 600
"""
import argparse, base64, json, os, sys, time
import urllib.request, urllib.error

APP_ID = os.environ.get("WANXIN_APP_ID", "6844124064")   # 腕信
DEFAULT_GROUP = os.environ.get("WANXIN_BETA_GROUP", "内部测试")

def b64u(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()

def der_to_raw(sig):
    i = 2 if sig[1] < 0x80 else 2 + (sig[1] & 0x3F)
    rlen = sig[i + 1]; r = sig[i + 2:i + 2 + rlen]
    j = i + 2 + rlen; slen = sig[j + 1]; s = sig[j + 2:j + 2 + slen]
    return r.lstrip(b"\x00").rjust(32, b"\x00") + s.lstrip(b"\x00").rjust(32, b"\x00")

def token(key_id, issuer, key_path):
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    key = serialization.load_pem_private_key(open(key_path, "rb").read(), password=None)
    hdr = b64u(json.dumps({"alg": "ES256", "kid": key_id, "typ": "JWT"}).encode())
    now = int(time.time())
    pl = b64u(json.dumps({"iss": issuer, "iat": now, "exp": now + 900,
                          "aud": "appstoreconnect-v1"}).encode())
    sig = key.sign(f"{hdr}.{pl}".encode(), ec.ECDSA(hashes.SHA256()))
    return f"{hdr}.{pl}.{b64u(der_to_raw(sig))}"

class ASC:
    def __init__(self, key_id, issuer, key_path):
        self.key_id, self.issuer, self.key_path = key_id, issuer, key_path
        self._tok, self._exp = None, 0

    def _token(self):
        # token 有效期 15 分钟，提前 2 分钟换新
        if self._tok is None or time.time() > self._exp - 120:
            self._tok = token(self.key_id, self.issuer, self.key_path)
            self._exp = time.time() + 900
        return self._tok

    def call(self, method, path, body=None):
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request("https://api.appstoreconnect.apple.com" + path,
                                     data=data, method=method)
        req.add_header("Authorization", "Bearer " + self._token())
        req.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                raw = r.read()
                return r.status, (json.loads(raw) if raw else {})
        except urllib.error.HTTPError as e:
            raw = e.read()
            try:
                return e.code, json.loads(raw)
            except Exception:
                return e.code, {"raw": raw.decode(errors="replace")[:400]}

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--build", required=True, help="构建号，例如 1214")
    ap.add_argument("--group-name", default=DEFAULT_GROUP)
    ap.add_argument("--wait", type=int, default=900, help="等 build 处理完成的最长秒数")
    a = ap.parse_args()

    key_id = os.environ["ASC_KEY_ID"]
    issuer = os.environ["ASC_ISSUER_ID"]
    key_path = os.path.expanduser(f"~/.private_keys/AuthKey_{key_id}.p8")
    api = ASC(key_id, issuer, key_path)

    # 1) 等 build 出现：altool 刚上传完时 Apple 那边还没建索引，
    #    立刻查会返回空列表（CI 里就是这么失败的）。所以要先轮询等它出现。
    deadline = time.time() + a.wait
    build = None
    while True:
        st, d = api.call("GET", f"/v1/builds?filter[app]={APP_ID}&filter[version]={a.build}&limit=1")
        if st != 200:
            sys.exit(f"查 build 失败 {st}: {json.dumps(d, ensure_ascii=False)[:300]}")
        items = d.get("data") or []
        if items:
            build = items[0]
            break
        if time.time() > deadline:
            sys.exit(f"等 build {a.build} 出现超时（{a.wait}s）；Apple 处理慢的话可加大 --wait")
        print(f"build {a.build} 尚未出现在 Apple 侧，等 20 秒…")
        time.sleep(20)
    bid = build["id"]
    while build["attributes"].get("processingState") != "VALID":
        if time.time() > deadline:
            sys.exit(f"build {a.build} 处理超时，当前 {build['attributes'].get('processingState')}")
        print(f"build {a.build} 处理中（{build['attributes'].get('processingState')}），等 20 秒…")
        time.sleep(20)
        st, d = api.call("GET", f"/v1/builds/{bid}")
        if st == 200:
            build = d["data"]
    print(f"build {a.build} 就绪 id={bid} state=VALID")

    # 2) 找组
    st, d = api.call("GET", f"/v1/betaGroups?filter[app]={APP_ID}&limit=50")
    if st != 200:
        sys.exit(f"查测试组失败 {st}: {json.dumps(d, ensure_ascii=False)[:300]}")
    gid = None
    for g in d.get("data") or []:
        if g["attributes"].get("name") == a.group_name:
            gid = g["id"]
            break
    if gid is None:
        names = [g["attributes"].get("name") for g in d.get("data") or []]
        sys.exit(f"没找到组「{a.group_name}」，现有: {names}")
    print(f"目标组 {a.group_name} id={gid}")

    # 3) 关联（幂等：已经在组里也返回 204）
    st, d = api.call("POST", f"/v1/betaGroups/{gid}/relationships/builds",
                     {"data": [{"type": "builds", "id": bid}]})
    if st not in (200, 204):
        sys.exit(f"挂组失败 {st}: {json.dumps(d, ensure_ascii=False)[:400]}")
    print(f"已把 build {a.build} 挂进「{a.group_name}」")

    # 4) 验证：从组一侧看 build 列表
    st, d = api.call("GET", f"/v1/betaGroups/{gid}/relationships/builds")
    if st == 200:
        ids = [x["id"] for x in d.get("data") or []]
        print(f"组内 build 数={len(ids)} 本次在列表中: {bid in ids}")
        if bid not in ids:
            sys.exit("挂组后校验失败：build 不在组里")

if __name__ == "__main__":
    main()