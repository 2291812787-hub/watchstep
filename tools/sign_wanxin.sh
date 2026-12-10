#!/bin/bash
# 逐层签名腕信包（纯手表形态）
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

echo "== identity =="
IDENT=$(security find-identity -v -p codesigning "$KC" | grep 'Apple Distribution' | head -1 | sed -E 's/.*"(.*)".*/\1/')
echo "identity: $IDENT"
[ -n "$IDENT" ] || { echo "no Apple Distribution identity"; exit 1; }

pick_profile() {
  local kw="$1"
  ls "$PROF_DIR" | grep -i "$kw" | head -1
}

ent_from_profile() {
  local prof="$PROF_DIR/$1" out="$2"
  security cms -D -i "$prof" > /tmp/p.plist
  /usr/libexec/PlistBuddy -x -c 'Print :Entitlements' /tmp/p.plist > "$out"
}

bundle_id_of() {
  /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Info.plist"
}

sign_bundle() {
  local b="$1" kw="$2"
  local prof_name; prof_name=$(pick_profile "$kw")
  [ -n "$prof_name" ] || { echo "profile for '$kw' not found"; exit 1; }
  local top_id; top_id=$(bundle_id_of "$b")
  security cms -D -i "$PROF_DIR/$prof_name" > /tmp/p.plist
  local prof_appid; prof_appid=$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:application-identifier' /tmp/p.plist)
  local id_in_prof="${prof_appid#*.}"
  if [ "$top_id" != "$id_in_prof" ]; then
    echo "::error::bundle id mismatch: $top_id vs $id_in_prof ($prof_name)"
    exit 1
  fi
  /usr/libexec/PlistBuddy -x -c 'Print :Entitlements' /tmp/p.plist > /tmp/ent.plist
  cp "$PROF_DIR/$prof_name" "$b/embedded.mobileprovision"
  echo ">> sign $top_id with $prof_name"
  /usr/bin/codesign -f -s "$IDENT" --keychain "$KC" \
    --entitlements /tmp/ent.plist --generate-entitlement-der "$b"
}

echo "== 先签最内层 =="
# 1) Widget / NotificationService (appex)
for x in "$APP"/PlugIns/*.appex; do
  [ -d "$x" ] || continue
  case "$(bundle_id_of "$x")" in
    *widgets)      sign_bundle "$x" widgets ;;
    *NotificationService) sign_bundle "$x" NotificationService ;;
    *) echo "skip $x" ;;
  esac
done

# 2) 内嵌 watch app（如果有嵌套的 /Watch）
for w in "$APP"/Watch/*.app; do
  [ -d "$w" ] || continue
  sign_bundle "$w" watchkitapp
done

# 3) 主体
sign_bundle "$APP" app

echo "== verify =="
/usr/bin/codesign -dv --verbose=2 "$APP" 2>&1 | grep -E 'Authority|Identifier'
find "$APP" -maxdepth 3 \( -name '*.appex' -o -name '*.app' \) -type d | while read -r b; do
  echo "-- $(bundle_id_of "$b")"
  /usr/bin/codesign -dv "$b" 2>&1 | grep -E 'Authority=|Identifier=' | head -2
done

echo "== ok =="