#!/usr/bin/env python3
"""Generic BE7000 a73 repack tool: fetch third-party APKs, retag to
aarch64_cortex-a73, re-sign with our key and build a publishable feed.

Design constraints (do not remove):
  * Target firmware kernel is Linux 7.3.8, ABI 4414b3b2..., aarch64_cortex-a73.
  * aarch64_generic / aarch64_cortex-a53|a72|a76 musl userland binaries run
    natively on the A73, so only the APK arch tag needs rewriting (same trick
    honk-retag.sh uses). noarch/all packages are kept as-is.
  * Anything containing a kernel module (*.ko) is REFUSED: its vermagic is
    tied to a different kernel and cannot be fixed by a tag rewrite. Those
    packages must go through the kernel-tree rebuild path instead.
  * Every APK is re-signed with our own key so the firmware trusts the feed.

Usage:
  custom-package.py --out DIR --key KEY.pem \
      --repo OWNER/NAME[@TAG] [--tag TAG] [--pattern GLOB] \
      [--url URL] [--package NAME ...] [--exact-package NAME ...] \
      [--merge-dir DIR] [--allow-empty]

  Sources may be combined: --repo pulls release assets from GitHub (one or
  more --repo allowed, each may pin its own @TAG), --url takes a direct APK
  URL (repeatable). --package filters by package name (substring) and
  --exact-package filters by exact apk name. With --merge-dir, existing APKs
  are carried into the new index; --allow-empty permits a re-index with zero
  newly repacked packages (the index must still contain carried APKs).
"""
import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.parse
import urllib.request
from pathlib import Path

TARGET_ARCH = "aarch64_cortex-a73"
# These aarch64 musl userlands are instruction-set compatible with the A73.
# apk prints arch with hyphens (aarch64_cortex-a53); keep that exact spelling.
RETAG_ARCHES = {"aarch64_generic", "aarch64_cortex-a53", "aarch64_cortex-a72",
                "aarch64_cortex-a76"}
NOARCH = {"all", "noarch"}


def run(*args, **kwargs):
    return subprocess.check_output(args, text=True, **kwargs)


def download(url, dest, token=None):
    headers = {"User-Agent": "be7000-custom-package"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, headers=headers)
    for attempt in range(4):
        try:
            with urllib.request.urlopen(req, timeout=240) as resp, open(dest, "wb") as f:
                shutil.copyfileobj(resp, f)
            return
        except Exception as exc:
            if attempt == 3:
                raise
            print(f"  retry {url}: {exc}", file=sys.stderr)


def adbdump(path, fmt="yaml"):
    return run("apk", "adbdump", f"--format={fmt}", str(path))


def yaml_scalar(text, key):
    m = re.search(rf"^  {re.escape(key)}: ?(.*)$", text, re.M)
    return m.group(1).strip() if m and not m.group(1).startswith(("|", ">")) else ""


def yaml_list(text, key):
    block = re.search(rf"^  {re.escape(key)}:(.*?)(?=^  [A-Za-z]|\Z)", text, re.M | re.S)
    if not block:
        return ""
    items = re.findall(r"^    - (.+)$", block.group(1), re.M)
    return " ".join(items)


def yaml_script(text, key):
    m = re.search(rf"^  {re.escape(key)}: \|[^\n]*\n((?:    .*\n?)*)", text, re.M)
    if not m:
        return ""
    return "\n".join(line[4:] for line in m.group(1).splitlines())


SCRIPT_SLOTS = ("pre-install", "post-install", "pre-upgrade", "post-upgrade",
                "pre-deinstall", "post-deinstall", "trigger")


def repack_one(src, outdir, key, pubkey_dir):
    """Rebuild one APK with a73 arch tag, our signature, all files/hooks kept."""
    dump = adbdump(src)
    name = yaml_scalar(dump, "name")
    version = yaml_scalar(dump, "version")
    arch = yaml_scalar(dump, "arch")
    if not name or not version:
        raise RuntimeError(f"cannot read name/version from {src}")

    with tempfile.TemporaryDirectory() as td:
        files = Path(td) / "files"
        files.mkdir()
        run("apk", "extract", "--allow-untrusted", "--destination", str(files), str(src))

        kmods = [p for p in files.rglob("*.ko")]
        if kmods:
            raise RuntimeError(
                f"REFUSED {name}-{version}: contains {len(kmods)} kernel module(s) "
                f"({', '.join(p.name for p in kmods[:3])}); kmod vermagic is tied to "
                f"a different kernel and must be rebuilt from the 7.3.8 kernel tree, "
                f"not retagged"
            )

        fields = {}
        for f in ("name", "version", "description", "license", "origin",
                  "maintainer", "url", "depends", "provides", "tags", "replaces"):
            val = yaml_list(dump, f) if f in ("depends", "provides", "tags", "replaces") else yaml_scalar(dump, f)
            if val:
                fields[f] = val

        if arch == TARGET_ARCH:
            fields["arch"] = TARGET_ARCH
            print(f"  already {TARGET_ARCH}, re-sign only")
        elif arch in RETAG_ARCHES:
            fields["arch"] = TARGET_ARCH
            print(f"  retag arch {arch} -> {TARGET_ARCH}")
        elif arch in NOARCH or not arch:
            fields["arch"] = arch or "all"
            print(f"  keep arch {fields['arch']}")
        else:
            raise RuntimeError(f"REFUSED {name}-{version}: unsupported arch '{arch}'")

        # Re-sign with our key.
        openssl_pub = str(Path(pubkey_dir) / "feed.pem")
        if not Path(openssl_pub).exists():
            run("openssl", "ec", "-in", str(key), "-pubout", "-out", openssl_pub)

        dest = outdir / f"{name}-{version}.apk"
        args = ["apk", "mkpkg", "--sign-key", str(key), "--files", str(files),
                "--output", str(dest)]
        for k, v in fields.items():
            args.extend(["--info", f"{k}:{v}"])
        for slot in SCRIPT_SLOTS:
            body = yaml_script(dump, slot)
            if body:
                sp = Path(td) / (slot.replace("-", "_") + ".sh")
                sp.write_text(body + "\n")
                args.extend(["--script", f"{slot}:{sp}"])
        run(*args)
        print(f"  wrote {dest.name}")
        return dest


def collect_sources(args):
    """Return a list of local APK paths (downloaded into a temp dir)."""
    work = Path(tempfile.mkdtemp(prefix="custom-src-"))
    apks = []
    token = os.environ.get("GH_TOKEN")

    for spec in args.repo:
        repo, sep, inline_tag = spec.partition("@")
        if "/" not in repo:
            raise RuntimeError(f"invalid repo source: {spec}")
        tag = inline_tag if sep else args.tag
        print(f"repo source: {repo} tag={tag or 'latest'}")
        api = f"https://api.github.com/repos/{repo}/releases"
        api += f"/tags/{urllib.parse.quote(tag)}" if tag else "/latest"
        req = urllib.request.Request(api, headers={
            "User-Agent": "be7000-custom-package",
            "Accept": "application/vnd.github+json",
            **({"Authorization": f"Bearer {token}"} if token else {}),
        })
        with urllib.request.urlopen(req, timeout=120) as resp:
            rel = json.loads(resp.read())
        tag = rel.get("tag_name")
        print(f"  release {tag}")
        assets = [a["browser_download_url"] for a in rel.get("assets", [])
                  if a["name"].endswith(".apk")]
        if args.pattern:
            pat = re.compile(args.pattern)
            assets = [u for u in assets if pat.search(urllib.parse.unquote(u))]
        if not assets:
            raise RuntimeError(f"no .apk assets in {repo} {tag} (pattern={args.pattern})")
        for u in assets:
            dst = work / urllib.parse.unquote(u.rsplit("/", 1)[-1])
            print(f"  download {dst.name}")
            download(u, dst, token=token)
            apks.append(dst)

    for url in args.url:
        name = urllib.parse.unquote(url.rsplit("/", 1)[-1]).split("?")[0]
        if not name.endswith(".apk"):
            raise RuntimeError(f"--url must point to an .apk: {url}")
        dst = work / name
        print(f"url source: {name}")
        download(url, dst)
        apks.append(dst)

    return work, apks


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True, type=Path)
    ap.add_argument("--key", required=True, type=Path)
    ap.add_argument("--repo", action="append", default=[], help="owner/name[@tag] (repeatable)")
    ap.add_argument("--tag", help="default release tag for --repo entries without @tag")
    ap.add_argument("--pattern", help="regex filter on asset filenames")
    ap.add_argument("--url", action="append", default=[], help="direct APK URL (repeatable)")
    ap.add_argument("--package", action="append", default=[], help="name substring filter (repeatable)")
    ap.add_argument("--exact-package", action="append", default=[], help="exact apk name filter (repeatable)")
    ap.add_argument("--merge-dir", help="existing feed dir: keep its APKs and re-index them together with new packages")
    ap.add_argument("--allow-empty", action="store_true", help="allow re-index with zero new packages when --merge-dir has APKs")
    args = ap.parse_args()

    if not args.repo and not args.url and not (args.merge_dir and args.allow_empty):
        ap.error("need --repo/--url or --merge-dir with --allow-empty")
    if not args.key.exists():
        ap.error(f"key not found: {args.key}")

    args.out.mkdir(parents=True, exist_ok=True)
    pubdir = args.out / "keys"
    pubdir.mkdir(exist_ok=True)

    srcdir, apks = collect_sources(args)
    if args.exact_package:
        exact = set(args.exact_package)
        apks = [p for p in apks if yaml_scalar(adbdump(p), "name") in exact]
    if args.package:
        def wanted(p):
            dump = adbdump(p)
            n = yaml_scalar(dump, "name")
            return any(w.lower() in n.lower() for w in args.package)
        apks = [p for p in apks if wanted(p)]

    if not apks and not args.allow_empty:
        raise RuntimeError("no APKs selected after filtering")

    # A release often ships the same package for many architectures. Repack
    # each package name exactly once, preferring the variant closest to a73.
    # Non-aarch64 builds (arm/x86/...) are dropped.
    arch_rank = {
        "aarch64_cortex-a73": 0, "aarch64_generic": 1,
        "aarch64_cortex-a53": 2, "aarch64_cortex-a72": 2, "aarch64_cortex-a76": 2,
        "all": 3, "noarch": 3,
    }
    best = {}
    for p in apks:
        dump = adbdump(p)
        n = yaml_scalar(dump, "name")
        a = yaml_scalar(dump, "arch")
        rank = arch_rank.get(a)
        if rank is None:
            print(f"  drop {p.name}: non-aarch64 arch '{a}'", file=sys.stderr)
            continue
        if n not in best or rank < best[n][0]:
            best[n] = (rank, p)
    apks = [p for _, p in sorted(best.values(), key=lambda x: (x[0], x[1].name))]
    print(f"dedup: {len(apks)} packages to repack")

    built = []
    refused = []
    for p in apks:
        print(f"repack {p.name}")
        try:
            built.append(repack_one(p, args.out, args.key, pubdir))
        except RuntimeError as exc:
            print(f"  SKIP: {exc}", file=sys.stderr)
            refused.append(str(exc))

    if not built and args.exact_package:
        raise RuntimeError(
            "none of the requested exact packages was found in the preset sources"
        )
    if not built and not args.allow_empty:
        raise RuntimeError("no packages were repacked (all refused or filtered out)")
    if refused:
        (args.out / "REFUSED.txt").write_text("\n".join(refused) + "\n")

    # Verify our own signatures, then build the signed index.
    for apk in built:
        run("apk", "verify", "--keys-dir", str(pubdir), str(apk))

    index_apks = list(built)
    carried = 0
    if args.merge_dir:
        merge = Path(args.merge_dir)
        existing = sorted(merge.glob("*.apk"))
        # Let newly built packages win over same-named old ones. Copy carried
        # APKs into out so out/ is the complete set the publisher writes back.
        new_names = {p.name for p in built}
        for p in existing:
            if p.name in new_names:
                continue
            dest = args.out / p.name
            if not dest.exists():
                shutil.copyfile(p, dest)
            index_apks.append(dest)
            carried += 1
        print(f"  carried over {carried} existing APKs from {merge}")

    if not index_apks:
        raise RuntimeError("REFUSING to build an empty feed index")

    run("apk", "mkndx", "--allow-untrusted", "--sign-key", str(args.key),
        "-o", str(args.out / "packages.adb"), *[str(p) for p in index_apks])
    run("apk", "verify", "--keys-dir", str(pubdir), str(args.out / "packages.adb"))
    print(f"OK: {len(built)} repacked + {carried} carried = "
          f"{len(index_apks)} packages indexed and verified in {args.out}")


if __name__ == "__main__":
    main()
