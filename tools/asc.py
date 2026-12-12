#!/usr/bin/env python3
"""App Store Connect API 小工具：注册 App ID（含 HealthKit）、建 App、造描述文件。

用法（--help 看全部）。
坑（都是踩过的）：
  * JWT 签名必须是 raw 64 字节 r||s，不是 DER；否则 401
  * 请求必须带 xxx-es 头（清缓存技巧），否则可能 403
"""
import argparse, base64, json, os, sys, time, urllib.request, urllib.error

KEY_DIR = "/var/minis/shared/keys/asc"
TEAM = "M9J47QVZX7"


def b64u(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def der_to_raw(sig: bytes) -> bytes:
    # SEQUENCE { INTEGER r, INTEGER s } -> r||s（各 32 字节）
    i = 2 if sig[1] < 0x80 else 2 + (sig[1] & 0x3F)
    rlen = sig[i + 1]
    r = sig[i + 2:i + 2 + rlen]
    j = i + 2 + rlen
    slen = sig[j + 1]
    s = sig[j + 2:j + 2 + slen]
    return r.lstrip(b"\x00").rjust(32, b"\x00") + s.lstrip(b"\x00").rjust(32, b"\x00")


def token(key_id="44W7L866HJ", issuer=None):
    issuer = issuer or os.environ.get("ASC_ISSUER")
    if not issuer:
        sys.exit("需要 ASC_ISSUER（Issuer ID）")
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    with open(f"{KEY_DIR}/AuthKey_{key_id}.p8", "rb") as f:
        key = serialization.load_pem_private_key(f.read(), password=None)
    hdr = b64u(json.dumps({"alg": "ES256", "kid": key_id, "typ": "JWT"}).encode())
    now = int(time.time())
    pl = b64u(json.dumps({"iss": issuer, "iat": now, "exp": now + 900, "aud": "appstoreconnect-v1"}).encode())
    sig = key.sign(f"{hdr}.{pl}".encode(), ec.ECDSA(hashes.SHA256()))
    return f"{hdr}.{pl}.{b64u(der_to_raw(sig))}"


def call(method, path, body=None, key_id="44W7L866HJ", ok=(200, 201, 204)):
    url = path if path.startswith("http") else "https://api.appstoreconnect.apple.com" + path
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Authorization", "Bearer " + token(key_id))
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


def cmd_ids(a):
    code, d = call("GET", "/v1/bundleIds?limit=200")
    if code != 200:
        print(code, d); return
    for x in d["data"]:
        at = x["attributes"]
        print(at["identifier"], "|", at.get("name"), "| seedId", at.get("seedId"), "| id", x["id"])


def cmd_apps(a):
    code, d = call("GET", "/v1/apps?limit=100&fields[apps]=name,bundleId,sku")
    if code != 200:
        print(code, d); return
    for x in d["data"]:
        at = x["attributes"]
        print(at.get("name"), "|", at.get("bundleId"), "|", at.get("sku"), "| id", x["id"])


def cmd_create_id(a):
    body = {
        "data": {
            "type": "bundleIds",
            "attributes": {"identifier": a.identifier, "name": a.name, "platform": "IOS"},
            "relationships": {
                "bundleIdCapabilities": {"data": [
                    {"type": "bundleIdCapabilities", "attributes": {"capabilityType": "HEALTHKIT"}},
                ]}
            },
        }
    }
    code, d = call("POST", "/v1/bundleIds", body)
    print(code, json.dumps(d, ensure_ascii=False)[:600])


def cmd_caps(a):
    code, d = call("GET", f"/v1/bundleIds/{a.id}/bundleIdCapabilities")
    print(code, d)
    code, d = call("POST", f"/v1/bundleIdCapabilities", {"data": {
        "type": "bundleIdCapabilities",
        "attributes": {"capabilityType": a.cap},
        "relationships": {"bundleId": {"data": {"type": "bundleIds", "id": a.id}}},
    }})
    print("enable", a.cap, code, json.dumps(d, ensure_ascii=False)[:400])


def cmd_profile(a):
    body = {
        "data": {
            "type": "profiles",
            "attributes": {"name": a.name, "profileType": a.type},
            "relationships": {
                "bundleId": {"data": {"type": "bundleIds", "id": a.bundle}},
                "certificates": {"data": [{"type": "certificates", "id": a.cert}]},
            },
        }
    }
    code, d = call("POST", "/v1/profiles", body)
    if code != 201:
        print(code, json.dumps(d, ensure_ascii=False)[:800]); return
    content = base64.b64decode(d["data"]["attributes"]["profileContent"])
    out = a.out or f"/tmp/{a.name.replace(' ', '_')}.mobileprovision"
    with open(out, "wb") as f:
        f.write(content)
    print("ok", out, len(content), "uuid", d["data"]["attributes"].get("uuid"))


def cmd_certs(a):
    code, d = call("GET", "/v1/certificates?limit=50&fields[certificates]=name,serialNumber,expirationDate,certificateType")
    print(code)
    for x in d.get("data", []):
        print(x["id"], x["attributes"])


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("ids").set_defaults(fn=cmd_ids)
    sub.add_parser("apps").set_defaults(fn=cmd_apps)
    sub.add_parser("certs").set_defaults(fn=cmd_certs)
    c = sub.add_parser("create-id"); c.add_argument("identifier"); c.add_argument("--name", default="Meditation")
    c.set_defaults(fn=cmd_create_id)
    c = sub.add_parser("cap"); c.add_argument("id"); c.add_argument("cap"); c.set_defaults(fn=cmd_caps)
    c = sub.add_parser("profile"); c.add_argument("--name", required=True); c.add_argument("--bundle", required=True)
    c.add_argument("--cert", required=True); c.add_argument("--type", default="IOS_APP_STORE")
    c.add_argument("--out", default=None); c.set_defaults(fn=cmd_profile)
    a = p.parse_args()
    a.fn(a)


if __name__ == "__main__":
    main()