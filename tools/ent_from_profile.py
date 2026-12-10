#!/usr/bin/env python3
"""Extract the plain-XML plist out of a CMS-wrapped .mobileprovision."""
import plistlib
import sys

raw = open(sys.argv[1], "rb").read()
start = raw.find(b"<?xml")
end = raw.find(b"</plist>")
if start < 0 or end < start:
    sys.exit("not a plist-wrapped profile: " + sys.argv[1])
profile = plistlib.loads(raw[start:end + 8])
plistlib.dump(profile["Entitlements"], open(sys.argv[2], "wb"))