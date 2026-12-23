#!/usr/bin/env python3
"""Repack an unsigned .ipa into a distribution-signed App Store .ipa.

Usage:
  repack_tf.py --ipa in.ipa --out out.ipa --profiles DIR \
      --identity "Apple Distribution: congcong huang (M9J47QVZX7)" \
      --map top.webchangming.step="WatchStep AS app" \
      --map top.webchangming.step.watchkitapp="WatchStep AS watchkitapp" \
      [--watch-only] [--container-id top.webchangming.step]

Signs innermost bundle first (widget -> NSE -> watch app -> container app),
embedding each profile and its entitlements, then rezips Payload/.
"""
import argparse
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import zipfile


def run(cmd):
    p = subprocess.run(cmd, capture_output=True, text=True)
    if p.returncode != 0:
        sys.stderr.write("FAILED: %s\n%s\n%s\n" % (" ".join(cmd), p.stdout, p.stderr))
        raise SystemExit(1)
    return p.stdout


def read_profile(path):
    out = subprocess.run(
        ["security", "cms", "-D", "-i", path], capture_output=True
    )
    if out.returncode != 0:
        raise SystemExit("cannot decode profile %s" % path)
    return plistlib.loads(out.stdout)


def find_bundles(root):
    """Every .app/.appex under Payload, nested ones included.

    2026-12-10: the original version pruned .app/.appex from `dirs`, so the walk
    never entered the container app and the nested watch app / widget / NSE were
    never signed -> "not signed using an Apple submission certificate".
    """
    found = []
    for base, dirs, _files in os.walk(root):
        for d in dirs:
            full = os.path.join(base, d)
            if d.endswith(".app") or d.endswith(".appex"):
                found.append(full)
    return found


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--ipa", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--profiles", required=True)
    ap.add_argument("--identity", required=True)
    ap.add_argument("--map", action="append", default=[])
    ap.add_argument("--watch-only", action="store_true")
    ap.add_argument("--container-id", default="")
    ap.add_argument("--build", default="")
    ap.add_argument("--version", default="")
    a = ap.parse_args()

    profile_for = {}
    for item in a.map:
        bid, name = item.split("=", 1)
        profile_for[bid] = name

    work = tempfile.mkdtemp(prefix="repack")
    with zipfile.ZipFile(a.ipa) as z:
        z.extractall(work)

    payload = os.path.join(work, "Payload")
    if not os.path.isdir(payload):
        raise SystemExit("no Payload/ in ipa")

    bundles = find_bundles(payload)
    if not bundles:
        raise SystemExit("no bundles found")
    # innermost (longest path) first
    bundles.sort(key=lambda p: p.count(os.sep), reverse=True)

    for bundle in bundles:
        info_path = os.path.join(bundle, "Info.plist")
        with open(info_path, "rb") as fh:
            info = plistlib.load(fh)
        bid = info.get("CFBundleIdentifier", "")
        print("== %s (%s)" % (bid, os.path.relpath(bundle, work)))

        if a.build:
            info["CFBundleVersion"] = a.build
            if bid.endswith(".watchkitapp") and a.version:
                info["CFBundleShortVersionString"] = a.version
            # 2026-12-23：原来只给主 App 改版本，扩展停在 1.1 而主 App 是 1.2，
            # Apple 判 "Invalid Code Signing (90179)" 拒收。
            # 规则：嵌套 bundle 的 CFBundleShortVersionString 必须与宿主一致。
            if a.version and a.container_id and (
                bid == a.container_id or bid.startswith(a.container_id + ".")
            ):
                info["CFBundleShortVersionString"] = a.version
            with open(info_path, "wb") as fh:
                plistlib.dump(info, fh)
            print("   build -> %s" % a.build)

        if a.watch_only:
            changed = False
            if bid.endswith(".watchkitapp"):
                if info.get("WKWatchOnly") is not True:
                    info["WKWatchOnly"] = True
                    changed = True
                for k in ("WKCompanionAppBundleIdentifier", "WKWatchOnlyContainer"):
                    if k in info and k != "WKWatchOnly":
                        info.pop(k, None)
                        changed = True
            if a.container_id and bid == a.container_id:
                if info.get("ITSWatchOnlyContainer") is not True:
                    info["ITSWatchOnlyContainer"] = True
                    changed = True
                if info.get("LSApplicationLaunchProhibited") is not True:
                    info["LSApplicationLaunchProhibited"] = True
                    changed = True
            if changed:
                with open(info_path, "wb") as fh:
                    plistlib.dump(info, fh)
                print("   patched watch-only keys")

        name = profile_for.get(bid)
        if not name:
            print("   WARNING: no profile mapped, skipped")
            continue
        prof_variants = [
            name + ".mobileprovision",
            name.replace(" ", "_") + ".mobileprovision",
        ]
        prof_path = None
        for v in prof_variants:
            cand = os.path.join(a.profiles, v)
            if os.path.exists(cand):
                prof_path = cand
                break
        if not prof_path:
            # fall back: any profile whose Entitlements app id matches
            for f in sorted(os.listdir(a.profiles)):
                if not f.endswith(".mobileprovision"):
                    continue
                try:
                    pl = read_profile(os.path.join(a.profiles, f))
                except SystemExit:
                    continue
                appid = pl.get("Entitlements", {}).get("application-identifier", "")
                if appid.endswith("." + bid):
                    prof_path = os.path.join(a.profiles, f)
                    break
        if not prof_path:
            raise SystemExit("no profile for %s" % bid)

        pl = read_profile(prof_path)
        ents = pl.get("Entitlements", {})
        print("   profile %s" % os.path.basename(prof_path))
        shutil.copyfile(prof_path, os.path.join(bundle, "embedded.mobileprovision"))
        ent_file = os.path.join(work, "ent_%s.plist" % bid.replace(".", "_"))
        with open(ent_file, "wb") as fh:
            plistlib.dump(ents, fh)

        run([
            "codesign", "--force", "--timestamp", "--generate-entitlement-der",
            "--sign", a.identity, "--entitlements", ent_file,
            "--identifier", bid, bundle,
        ])

    # verify outer bundle
    outer = [b for b in bundles if a.container_id and b.endswith(a.container_id + ".app")]
    target = outer[0] if outer else bundles[-1]
    run(["codesign", "--verify", "--deep", "--strict", "--verbose=2", target])

    out_dir = os.path.dirname(os.path.abspath(a.out)) or "."
    tmp_ipa = os.path.join(out_dir, "signed_tmp.ipa")
    if os.path.exists(tmp_ipa):
        os.remove(tmp_ipa)
    subprocess.run(
        ["ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", "Payload", tmp_ipa],
        cwd=work, check=True,
    )
    shutil.move(tmp_ipa, a.out)
    print("wrote %s (%d bytes)" % (a.out, os.path.getsize(a.out)))
    shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    main()
