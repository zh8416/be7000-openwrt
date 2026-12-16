#!/usr/bin/env python3
"""Resolve and download APK dependencies for the preinstalled firmware apps.

The chroot apk on the build runner cannot reach the network, so we use apk's
own solver against local copies of the repository indexes, then download the
selected APKs into an offline feed. rootfs.sh installs them with --no-network.
"""
import os
import re
import shutil
import subprocess
import sys
import urllib.request
from pathlib import Path

INDEXES = [
    "https://zh8416.github.io/be7000-openwrt/feed/honk/aarch64_cortex-a73",
    "https://zh8416.github.io/be7000-openwrt/feed/main-d958caf/aarch64_cortex-a73/kenzok8",
    "https://zh8416.github.io/be7000-openwrt/feed/main-d958caf/aarch64_cortex-a73/base",
    "https://zh8416.github.io/be7000-openwrt/feed/main-d958caf/aarch64_cortex-a73/packages",
    "https://zh8416.github.io/be7000-openwrt/feed/main-d958caf/aarch64_cortex-a73/luci",
    "https://zh8416.github.io/be7000-openwrt/feed/main-d958caf/aarch64_cortex-a73/beamextras",
    "https://zh8416.github.io/be7000-openwrt/feed/main-d958caf/aarch64_cortex-a73/roamd",
    "https://zh8416.github.io/be7000-openwrt/feed/extra/aarch64_cortex-a73",
    "https://zh8416.github.io/be7000-openwrt/feed/hybrid-failover/aarch64_cortex-a73",
    "https://zh8416.github.io/be7000-openwrt/feed/steer/aarch64_cortex-a73",
    "https://zh8416.github.io/be7000-openwrt/feed/beam-1.6.0/aarch64_cortex-a73/base",
    # New-ABI kmod feed, so apk's solver can resolve honk's kmod dependencies.
    "https://zh8416.github.io/be7000-openwrt/feed/targets/qualcommbe/ipq95xx/4414b3b2bc100f84c0e94bb16c61f858/packages",
]

TARGETS = [
    "honk=2026.12.04.4-r1",
    "luci-app-honk=2026.12.04.3-r1",
    "vmlinux-btf=7.3.8-r1",
    "luci-app-openclash=0.47.156",
]

OUTDIR = Path(sys.argv[1])
ROOT = Path(sys.argv[2]) if len(sys.argv) > 2 else Path('root')
CACHE = Path('preload-indexes')
REPOS = Path('preload-repos')


def run(*args, **kwargs):
    return subprocess.check_output(args, text=True, **kwargs)


def download(url, dest):
    req = urllib.request.Request(url, headers={'User-Agent': 'beam-firmware-build'})
    for attempt in range(4):
        try:
            with urllib.request.urlopen(req, timeout=180) as resp, open(dest, 'wb') as f:
                f.write(resp.read())
            return
        except Exception:
            if attempt == 3:
                raise


def parse_index(text, base):
    """Return {name: [(version, repo)]} from an adbdump YAML index."""
    packages = {}
    cur_name = cur_version = None
    for line in text.splitlines():
        if line.startswith('  - name: '):
            cur_name = line[len('  - name: '):].strip()
            cur_version = ''
        elif cur_name and line.startswith('    version: '):
            cur_version = line[len('    version: '):].strip()
            packages.setdefault(cur_name, []).append((cur_version, base))
            cur_name = None
    return packages


def main():
    OUTDIR.mkdir(parents=True, exist_ok=True)
    CACHE.mkdir(exist_ok=True)
    REPOS.mkdir(exist_ok=True)

    # 1. Fetch indexes and lay them out as local apk repositories.
    all_packages = {}
    repo_paths = []
    for base in INDEXES:
        cache_name = re.sub(r'[^A-Za-z0-9]+', '_', base.split('be7000-openwrt/', 1)[-1]).strip('_')
        index_path = CACHE / (cache_name + '.adb')
        if not index_path.exists():
            print(f'fetch index {base}/packages.adb')
            download(base + '/packages.adb', index_path)
        dump = run('apk', 'adbdump', '--format=yaml', str(index_path))
        for name, versions in parse_index(dump, base).items():
            all_packages.setdefault(name, []).extend(versions)

        repo_dir = REPOS / cache_name / 'aarch64_cortex-a73'
        repo_dir.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(index_path, repo_dir / 'APKINDEX.tar.gz')
        repo_paths.append(repo_dir.parent)

    repos_file = REPOS / 'repos.list'
    repos_file.write_text('\n'.join(str(p.resolve()) for p in repo_paths) + '\n')

    # 2. Let apk's solver compute the full dependency closure.
    print('solving dependencies')
    result = run('apk', '--root', str(ROOT), '--repositories-file', str(repos_file),
                 '--no-cache', '--no-network', '--simulate', 'add', *TARGETS,
                 stderr=subprocess.STDOUT)

    selected = []
    for line in result.splitlines():
        m = re.match(r'^\(\s*\d+/\d+\)\s+Installing\s+(\S+)', line)
        if m:
            selected.append(m.group(1))
    print(f'solver selected {len(selected)} packages')
    print('\n'.join('  ' + s for s in selected))

    # 3. Download every selected APK (except kmod/kernel, installed offline).
    seen = set()
    for spec in selected:
        name = re.split(r'[=<>]', spec, maxsplit=1)[0].strip()
        if name == 'kernel' or name.startswith('kmod-'):
            continue
        if name in seen:
            continue
        seen.add(name)
        versions = all_packages.get(name, [])
        if not versions:
            print(f'warning: no index entry for {name}, skipping')
            continue
        version, base = versions[0]
        filename = f'{name}-{version}.apk'
        dest = OUTDIR / filename
        if dest.exists():
            continue
        url = f'{base}/{filename}'
        print(f'download {url}')
        download(url, dest)

    keys = ROOT / 'etc/apk/keys'
    # Packages retain their upstream signatures (already trusted by rootfs).
    # Only the index is signed with this build's key.
    run('apk', 'mkndx', '--allow-untrusted', '--keys-dir', str(keys),
        '--sign-key', os.environ['SIGN_KEY'],
        '-o', str(OUTDIR / 'packages.adb'), *sorted(OUTDIR.glob('*.apk')))
    print(f'preload feed ready: {len(list(OUTDIR.glob("*.apk")))} APKs')


if __name__ == '__main__':
    main()
