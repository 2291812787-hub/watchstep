#!/bin/bash
# 逐层签名腕信包（纯手表形态：主体就是 watch app）
# 注意：macOS 自带 /bin/bash 是 3.2，不能用 declare -A / 关联数组
# 用法: sign_wanxin.sh <app路径> <描述文件目录> <p12> <p12密码>
set -euo pipefail

APP="$1"
PROF_DIR="$2"
P12="$3"
P12_PASS="$4"
KC="build.keychain"
MAP="/tmp/prof_map.txt"
: > "$MAP"

echo "== keychain =="
security create-keychain -p ci "$KC" 2>/dev/null || security unlock-keychain -p ci "$KC"
security set-keychain-settings -lut 21600 "$KC"
security unlock-keychain -p ci "$KC"
security import "$P12" -k "$KC" -P "$P12_PASS" -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple: -s -k ci "$KC" >/dev/null
security list-keychains -d user -s "$KC" $(security list-keychains -d user | sed 's/"//g')

IDENT=$(security find-identity -v -p codesigning "$KC" | grep 'Apple Distribution' | head -1 | sed -E 's/.*"(.*)".*/\1/')
echo "identity: $IDENT"
[ -n "$IDENT" ] || { echo "::error::no Apple Distribution identity"; exit 1; }

echo "== 建 bundleId -> profile 映射 =="
for f in "$PROF_DIR"/*.mobileprovision; do
  [ -f "$f" ] || continue
  security cms -D -i "$f" > /tmp/pair.plist 2>/dev/null || continue
  aid=$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:application-identifier' /tmp/pair.plist 2>/dev/null || true)
  [ -n "$aid" ] || continue
  bid="${aid#*.}"
  echo "$bid|$f" >> "$MAP"
  echo "  $bid -> $(basename "$f")"
done

profile_for() {
  # $1 = bundle id, 输出描述文件路径
  grep -F "$1|" "$MAP" | head -1 | cut -d'|' -f2-
}

sign_bundle() {
  local b="$1" bid prof
  bid=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$b/Info.plist")
  prof=$(profile_for "$bid")
  if [ -z "$prof" ]; then
    echo "::error::no profile for bundle id: $bid"
    cut -d'|' -f1 "$MAP" | sed 's/^/  available: /'
    exit 1
  fi
  security cms -D -i "$prof" > /tmp/ent_src.plist
  /usr/libexec/PlistBuddy -x -c 'Print :Entitlements' /tmp/ent_src.plist > /tmp/ent.plist
  cp "$prof" "$b/embedded.mobileprovision"
  echo ">> sign $bid  <- $(basename "$prof")"
  /usr/bin/codesign -f -s "$IDENT" --keychain "$KC" \
    --entitlements /tmp/ent.plist --generate-entitlement-der "$b"
}

echo "== 从内往外签 =="
find "$APP" -name '*.appex' -type d > /tmp/appex.txt
find "$APP" -name '*.app' -type d | grep -v "^${APP}$" > /tmp/inner.txt || true

if [ -s /tmp/appex.txt ]; then
  while read -r x; do sign_bundle "$x"; done < /tmp/appex.txt
fi
if [ -s /tmp/inner.txt ]; then
  while read -r x; do sign_bundle "$x"; done < /tmp/inner.txt
fi
sign_bundle "$APP"

echo "== verify =="
/usr/bin/codesign -dv --verbose=2 "$APP" 2>&1 | grep -E 'Authority|Identifier|TeamIdentifier' || true
/usr/bin/codesign --verify --deep --strict --verbose=2 "$APP" 2>&1 | tail -6 || true

echo "== ok =="