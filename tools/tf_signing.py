#!/usr/bin/env python3
"""Generate project-tf.yml: same as project.yml but with manual TestFlight signing.

Usage: python3 tools/tf_signing.py <build_number>
Writes project-tf.yml next to project.yml.
"""
import sys, os
import yaml

BUILD = sys.argv[1] if len(sys.argv) > 1 else None
TEAM = "M9J47QVZX7"

# bundle id -> profile display name (created via App Store Connect API)
PROFILES = {
    "top.webchangming.step": "WatchStep AS app",
    "top.webchangming.step.watchkitapp": "WatchStep AS watchkitapp",
    "top.webchangming.step.watchkitapp.widget": "WatchStep AS widgets",
    "top.webchangming.step.watchkitapp.NotificationService": "WatchStep AS NotificationService",
    "top.webchangming.x3": "X3 AS app",
    "top.webchangming.x3.watchkitapp": "X3 AS watchkitapp",
    "top.webchangming.x3.watchkitapp.widget": "X3 AS widgets",
}

def main():
    src = sys.argv[2] if len(sys.argv) > 2 else "project.yml"
    spec = yaml.safe_load(open(src, encoding="utf-8"))
    for name, tgt in spec.get("targets", {}).items():
        bid = (tgt.get("settings") or {}).get("base", {}).get("PRODUCT_BUNDLE_IDENTIFIER")
        prof = PROFILES.get(bid)
        if not prof:
            print("WARN no profile for target", name, bid)
            continue
        base = tgt.setdefault("settings", {}).setdefault("base", {})
        base.update({
            "PRODUCT_BUNDLE_IDENTIFIER": bid,
            "CODE_SIGNING_ALLOWED": "YES",
            "CODE_SIGNING_REQUIRED": "YES",
            "CODE_SIGN_STYLE": "Manual",
            "CODE_SIGN_IDENTITY": "Apple Distribution",
            "DEVELOPMENT_TEAM": TEAM,
            "PROVISIONING_PROFILE_SPECIFIER": prof,
        })
        if BUILD:
            base["CURRENT_PROJECT_VERSION"] = str(BUILD)
    out = "project-tf.yml"
    with open(out, "w", encoding="utf-8") as f:
        yaml.safe_dump(spec, f, allow_unicode=True, sort_keys=False, default_flow_style=False)
    print("wrote", out)

main()
