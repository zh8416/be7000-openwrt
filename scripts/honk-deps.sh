#!/bin/sh
# Retag OpenWrt 25.12.0 aarch64_generic dependency apks to native
# aarch64_cortex-a73 for the BE7000, resign with our own key and leave them
# ready for apk mkndx. honk declares these four as hard depends; the fork's
# self-adapted a73 repos carry none of them, so without this the solver
# refuses to select honk.
#
# Sources (all signed by upstream, re-signed here with our key):
#   coreutils-stat  official 25.12.0 aarch64_generic/packages
#   sqlite3-cli     official 25.12.0 aarch64_generic/packages
#   v2ray-geoip     dllkids 25.12 aarch64_generic (noarch)
#   v2ray-geosite   dllkids 25.12 aarch64_generic (noarch)
#
# Two rewrites are required:
#   1) arch aarch64_generic -> aarch64_cortex-a73 (noarch stays noarch)
#   2) sqlite3-cli's "libsqlite3-0=3.53.1-r1" -> "libsqlite3-0" because the
#      fork's a73 repo ships 3.53.4-r1; a hard version pin would fail to solve.
set -eu

OUTDIR=${1:-/out}
TMP=/tmp/honk-deps
mkdir -p "$OUTDIR" "$TMP"

OWRT=https://downloads.openwrt.org/releases/25.12.0/packages/aarch64_generic/packages
DLL=https://down.dllkids.xyz/openwrt-feed/25.12/aarch64_generic

# name | url
cat > "$TMP/sources" <<EOF
coreutils-stat	$OWRT/coreutils-stat-9.9-r2.apk
sqlite3-cli	$OWRT/sqlite3-cli-3.53.1-r1.apk
v2ray-geoip	$DLL/v2ray-geoip-202612050636-r1.apk
v2ray-geosite	$DLL/v2ray-geosite-20261210040053-r1.apk
EOF

mkdir -p /tmp/keys
openssl ec -in /key.pem -pubout -out /tmp/keys/feed.pem 2>/dev/null

# Extract a scalar from the info: section.
yaml_scalar() {
  sed -n "s/^  $2: //p" "$1" | head -1
}

# Extract a 4-space-indented list under a top-level key (depends/provides).
yaml_list() {
  awk -v key="$2" '
    $0 ~ "^  " key ":" { f=1; next }
    f && /^    - / { sub(/^    - /, ""); print; next }
    f && /^  [A-Za-z]/ { f=0 }
  ' "$1" | paste -sd' ' -
}

while IFS='	' read -r name url; do
  [ -n "$name" ] || continue
  src="$TMP/$name.apk"
  echo "================ deps: $name ================"
  curl -fsSL --max-time 240 "$url" -o "$src"
  apk adbdump --format=yaml "$src" > "$TMP/meta.yaml"

  version=$(yaml_scalar "$TMP/meta.yaml" version)
  arch=$(yaml_scalar "$TMP/meta.yaml" arch)
  desc=$(yaml_scalar "$TMP/meta.yaml" description)
  lic=$(yaml_scalar "$TMP/meta.yaml" license)
  origin=$(yaml_scalar "$TMP/meta.yaml" origin)
  maint=$(yaml_scalar "$TMP/meta.yaml" maintainer)
  urlf=$(yaml_scalar "$TMP/meta.yaml" url)
  depends=$(yaml_list "$TMP/meta.yaml" depends)
  provides=$(yaml_list "$TMP/meta.yaml" provides)

  # Rewrite the hard sqlite3 pin to an unversioned dependency.
  if [ "$name" = "sqlite3-cli" ]; then
    depends=$(printf '%s\n' "$depends" | tr ' ' '\n' \
      | sed 's/^libsqlite3-0=.*/libsqlite3-0/' \
      | grep -v '^$' | sort -u | paste -sd' ' -)
  fi
  echo "  arch=$arch version=$version"
  echo "  depends=$depends"

  rm -rf "$TMP/root" && mkdir -p "$TMP/root"
  apk extract --allow-untrusted --destination "$TMP/root" "$src"
  nfiles=$(find "$TMP/root" -type f | wc -l)

  set -- --info "name:$name" --info "version:$version"
  if [ "$arch" = "aarch64_generic" ]; then
    set -- "$@" --info "arch:aarch64_cortex-a73"
  else
    set -- "$@" --info "arch:$arch"
  fi
  [ -n "$desc" ]   && set -- "$@" --info "description:$desc"
  [ -n "$lic" ]    && set -- "$@" --info "license:$lic"
  [ -n "$origin" ] && set -- "$@" --info "origin:$origin"
  [ -n "$maint" ]  && set -- "$@" --info "maintainer:$maint"
  [ -n "$urlf" ]   && set -- "$@" --info "url:$urlf"
  [ -n "$depends" ]  && set -- "$@" --info "depends:$depends"
  [ -n "$provides" ] && set -- "$@" --info "provides:$provides"

  # name-version.apk only: apk builds the download URL from the index as
  # name-version.apk; an -a73 suffix makes apk get 404 on install.
  out="$OUTDIR/${name}-${version}.apk"
  apk mkpkg --sign-key /key.pem "$@" --files "$TMP/root" --output "$out"
  apk verify --keys-dir /tmp/keys "$out" >/dev/null
  newarch=$(apk adbdump --format=yaml "$out" | sed -n 's/^  arch: //p' | head -1)
  newn=$(apk adbdump --format=yaml "$out" | grep -c '^  - path:' || true)
  echo "  built $out (arch=$newarch, files=$nfiles, meta paths=$newn)"
done < "$TMP/sources"

echo "=== HONK DEPS RETAG DONE ==="
ls -la "$OUTDIR"
