#!/usr/bin/env bash
# Sign one bundle with its App Store profile: embed the profile, convert it to
# an entitlements plist, then codesign with the distribution identity.
set -e

bundle="$1"
prof="$2"
identity="$3"

cp "$prof" "$bundle/embedded.mobileprovision"
python3 tools/ent_from_profile.py "$prof" /tmp/ent.plist

codesign --force --timestamp --generate-entitlement-der \
  --sign "$identity" --entitlements /tmp/ent.plist "$bundle"

codesign -dv --verbose=2 "$bundle" 2>&1 | grep -E "Identifier|Authority" | head -3