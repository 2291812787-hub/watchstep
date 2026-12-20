#!/usr/bin/env python3
"""WatchStep CI 现场签发分发证书 + 三个 App Store 描述文件。

为什么不用固定 p12：
  2026-12-17 TestFlight 上传被 Apple 拒收（409 Certificate Revoked）——
  secrets.CERT_P12_B64 里那张固定证书（serial 902933...）被吊销了，
  而吊销的原因很可能就是 ci_cert.py 的"删最旧"规则把在用的那张删掉了。

现在的做法：
  每次 CI 现场生成 RSA 私钥 + CSR → Apple 签发一张新 Distribution 证书 →
  拼成无口令 p12 直接导入 keychain。证书不进 secret，永远不会"过期或被删"。

重要修正（相对 growth 版本）：
  **不再删除任何已存在的证书**。Apple 允许同时持有 2 张 Distribution 证书；
  如果已经满 2 张，就复用其中一张最新的（但私钥在别人手里，用不了）→
  这种情况直接报错退出，让人知道要先在后台清一张，
  而不是程序自作主张吊销 —— 那正是今天这次故障的成因。

用法：
  ASC_KEY_ID / ASC_ISSUER_ID / ASC_KEY_P8 三个环境变量必填
  python3 tools/ci_cert.py --out . 
输出：
  ci_dist.p12                          （口令为空）
  profiles/App_AppStore.mobileprovision
  profiles/Watch_AppStore.mobileprovision
  profiles/NSE_AppStore.mobileprovision
  profiles/Widget_AppStore.mobileprovision
"""
import argparse
import base64
import json
import os
import sys
import time
import urllib.error
import urllib.request

ASC = "https://api.appstoreconnect.apple.com"

# 四个 target 的 Bundle ID（与 project.yml 保持一致）
TARGETS = [
    ("top.webchangming.step", "App"),
    ("top.webchangming.step.watchkitapp", "Watch"),
    ("top.webchangming.step.watchkitapp.NotificationService", "NSE"),
    ("top.webchangming.step.watchkitapp.widget", "Widget"),
]


def b64u(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def der_to_raw(sig: bytes) -> bytes:
    i = 2 if sig[1] < 0x80 else 2 + (sig[1] & 0x3F)
    rlen = sig[i + 1]
    r = sig[i + 2:i + 2 + rlen]
    j = i + 2 + rlen
    slen = sig[j + 1]
    s = sig[j + 2:j + 2 + slen]
    return r.lstrip(b"\x00").rjust(32, b"\x00") + s.lstrip(b"\x00").rjust(32, b"\x00")


def token(key_id: str, issuer: str, key_pem: str) -> str:
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec

    key = serialization.load_pem_private_key(key_pem.encode(), password=None)
    hdr = b64u(json.dumps({"alg": "ES256", "kid": key_id, "typ": "JWT"}).encode())
    now = int(time.time())
    pl = b64u(json.dumps({
        "iss": issuer, "iat": now, "exp": now + 900, "aud": "appstoreconnect-v1"
    }).encode())
    sig = key.sign(f"{hdr}.{pl}".encode(), ec.ECDSA(hashes.SHA256()))
    return f"{hdr}.{pl}.{b64u(der_to_raw(sig))}"


def call(method, path, body=None, ok=(200, 201, 204), tok=""):
    url = path if path.startswith("http") else ASC + path
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Authorization", "Bearer " + tok)
    if data:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=90) as r:
            raw = r.read().decode()
            return r.status, (json.loads(raw) if raw.strip() else {})
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read().decode() or "{}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=".")
    a = ap.parse_args()

    key_id = os.environ["ASC_KEY_ID"]
    issuer = os.environ["ASC_ISSUER_ID"]
    pem = os.environ["ASC_KEY_P8"]
    tok = token(key_id, issuer, pem)

    # ---- 1) 看现有 DISTRIBUTION 证书（不删任何东西） ----
    code, d = call("GET", "/v1/certificates?limit=50", tok=tok)
    if code != 200:
        print("list certs failed", code, json.dumps(d)[:300], file=sys.stderr)
        return 1
    dist = [x for x in d.get("data", []) if x["attributes"]["certificateType"] == "DISTRIBUTION"]
    print(f"existing DISTRIBUTION certs: {len(dist)}")
    for x in dist:
        print("  ", x["id"], x["attributes"]["expirationDate"])

    if len(dist) >= 2:
        # 满 2 张 = 必须先在 Apple 后台清一张，否则新证书建不出来。
        # 绝不自动吊销：今天这次 409 就是被自动吊销害的。
        print("ERROR: 已经满 2 张 Distribution 证书，Apple 不允许再建。", file=sys.stderr)
        print("请在 developer.apple.com → Certificates 里手动吊销一张后再跑。", file=sys.stderr)
        for x in dist:
            print("  ", x["id"], x["attributes"]["expirationDate"], file=sys.stderr)
        return 2

    # ---- 2) 生成私钥 + CSR ----
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import rsa
    from cryptography.x509.oid import NameOID

    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    csr = (x509.CertificateSigningRequestBuilder()
           .subject_name(x509.Name([
               x509.NameAttribute(NameOID.COMMON_NAME, "WatchStep CI"),
               x509.NameAttribute(NameOID.COUNTRY_NAME, "CN"),
           ]))
           .sign(key, hashes.SHA256()))
    csr_b64 = base64.b64encode(csr.public_bytes(serialization.Encoding.DER)).decode()

    # ---- 3) 让 Apple 签发 ----
    body = {"data": {"type": "certificates", "attributes": {
        "certificateType": "DISTRIBUTION", "csrContent": csr_b64}}}
    code, d = call("POST", "/v1/certificates", body, tok=tok)
    if code != 201:
        print("cert create failed", code, json.dumps(d, ensure_ascii=False)[:600], file=sys.stderr)
        return 1
    cert_id = d["data"]["id"]
    leaf = base64.b64decode(d["data"]["attributes"]["certificateContent"])
    print("new cert", cert_id)

    # ---- 4) 拼无口令 p12 ----
    from cryptography.hazmat.primitives.serialization import pkcs12
    os.makedirs(a.out, exist_ok=True)
    leaf_obj = x509.load_der_x509_certificate(leaf)
    p12 = pkcs12.serialize_key_and_certificates(
        name=b"WatchStep CI", key=key, cert=leaf_obj, cas=None,
        encryption_algorithm=serialization.NoEncryption())
    p12_path = os.path.join(a.out, "ci_dist.p12")
    with open(p12_path, "wb") as f:
        f.write(p12)
    print("wrote", p12_path)

    # ---- 5) 四个 target 各建一张 App Store 描述文件 ----
    prof_dir = os.path.join(a.out, "profiles")
    os.makedirs(prof_dir, exist_ok=True)
    for bundle_id, label in TARGETS:
        code, d = call("GET", f"/v1/bundleIds?filter[identifier]={bundle_id}", tok=tok)
        if code != 200 or not d.get("data"):
            print(f"bundle id not found: {bundle_id} ({code})", file=sys.stderr)
            return 1
        bid = d["data"][0]["id"]

        pname = f"WatchStep CI {label}"
        # 同名会 409，先删旧的同名描述文件（描述文件不是证书，删了无副作用）
        code, pd = call("GET", "/v1/profiles?limit=50", tok=tok)
        if code == 200:
            for p in pd.get("data", []):
                if p["attributes"]["name"] == pname:
                    c, _ = call("DELETE", f"/v1/profiles/{p['id']}", tok=tok)
                    print("  deleted old profile", pname, c)

        pbody = {"data": {"type": "profiles", "attributes": {
            "name": pname, "profileType": "IOS_APP_STORE"},
            "relationships": {
                "bundleId": {"data": {"type": "bundleIds", "id": bid}},
                "certificates": {"data": [{"type": "certificates", "id": cert_id}]}}}}
        code, d = call("POST", "/v1/profiles", pbody, tok=tok)
        if code != 201:
            print(f"profile create failed {bundle_id}", code,
                  json.dumps(d, ensure_ascii=False)[:600], file=sys.stderr)
            return 1
        out = os.path.join(prof_dir, f"{label}_AppStore.mobileprovision")
        with open(out, "wb") as f:
            f.write(base64.b64decode(d["data"]["attributes"]["profileContent"]))
        print("wrote", out)

    print("CERT_ID", cert_id)
    return 0


if __name__ == "__main__":
    sys.exit(main())