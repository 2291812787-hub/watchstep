#!/bin/bash
# 逐层签名腕信包（纯手表形态：主体就是 watch app）
# 用法: sign_wanxin.sh <app路径> <描述文件目录> <p12> <p12密码>
set -euo pipefail

APP="$1"
PROF_DIR="$2"
P12="$3"
P12_PASS="$4"
KC="build.keychain"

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

# bundleId -> 描述文件
declare -A PROF_OF
for f in "$PROF_DIR"/*.mobileprovision; do
  security cms -D -i "$f" > /tmp/pair.plist 2>/dev/null || continue
  aid=$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:application-identifier' /tmp/pair.plist 2>/dev/null || true)
  [ -n "$aid" ] || continue
  PROF_OF["${aid#*.}"]="$f"
  echo "profile: ${aid#*.} -> $(basename "$f")"
done

sign_bundle() {
  local b="$1"
  local bid
  bid=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$b/Info.plist")
  local prof="${PROF_OF[$bid]:-}"
  if [ -z "$prof" ]; then
    echo "::error::no profile for bundle id: $bid"
    printf '  available: %s\n' "${!PROF_OF[@]}"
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
# 1) 所有 appex（最内层）
for x in $(find "$APP" -name '*.appex' -type d); do
  sign_bundle "$x"
done
# 2) 嵌套的 .app（纯手表形态通常没有，但保留以防）
for x in $(find "$APP" -name '*.app' -type d | grep -v "^$APP$"); do
  sign_bundle "$x"
done
# 3) 主体
sign_bundle "$APP"

echo "== verify =="
/usr/bin/codesign -dv --verbose=2 "$APP" 2>&1 | grep -E 'Authority|Identifier|TeamIdentifier' || true
/usr/bin/codesign --verify --deep --strict --verbose=2 "$APP" 2>&1 | tail -6 || true

echo "== ok =="