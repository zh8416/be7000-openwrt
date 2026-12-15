#!/bin/sh
# Retag kenzok8/openwrt-honk aarch64_generic packages to aarch64_cortex-a73.
# The honk core is a generic aarch64 musl binary (same one used for a53/a72/a76),
# so it runs natively on the BE7000's Cortex-A73. We only need to rebuild the
# apk container with the a73 arch tag, keeping all files, deps, provides and
# maintainer scripts, then sign with our own key.
set -eu

SRCDIR=/in
OUTDIR=/out
mkdir -p "$OUTDIR"

mkdir -p /tmp/keys
openssl ec -in /key.pem -pubout -out /tmp/keys/feed.pem 2>/dev/null

# Extract a YAML block scalar that lives under the top-level "scripts:" key.
# Script keys are indented 2 spaces ("  pre-install: |") and their body is
# indented 4 spaces. Usage: yaml_block <yaml> <script-key> <outfile>
yaml_block() {
  awk -v key="$2" '
    $0 ~ "^  " key ": " { inblock=1; next }
    inblock {
      # a new 2-space key (another script) or a top-level key ends the block
      if ($0 ~ /^  [A-Za-z][A-Za-z-]*:/ || $0 ~ /^[A-Za-z_]/) { inblock=0; next }
      line=$0; sub(/^    /, "", line)
      print line
    }
  ' "$1" > "$3"
}

# Pull a scalar from the info: section.
yaml_scalar() {
  sed -n "s/^  $2: //p" "$1" | head -1
}

for src in "$SRCDIR"/*.apk; do
  base=$(basename "$src")
  echo "================ retag $base ================"
  apk adbdump --format=yaml "$src" > /tmp/meta.yaml

  name=$(yaml_scalar /tmp/meta.yaml name)
  version=$(yaml_scalar /tmp/meta.yaml version)
  arch=$(yaml_scalar /tmp/meta.yaml arch)
  desc=$(yaml_scalar /tmp/meta.yaml description)
  lic=$(yaml_scalar /tmp/meta.yaml license)
  origin=$(yaml_scalar /tmp/meta.yaml origin)
  maint=$(yaml_scalar /tmp/meta.yaml maintainer)
  url=$(yaml_scalar /tmp/meta.yaml url)
  echo "name=$name version=$version arch=$arch"

  # depends/provides are 4-space-indented list items under info:
  depends=$(awk '/^  depends:/{f=1;next} f&&/^    - /{sub(/^    - /,"");print;next} f&&/^  [A-Za-z]/{f=0}' /tmp/meta.yaml | paste -sd' ' -)
  provides=$(awk '/^  provides:/{f=1;next} f&&/^    - /{sub(/^    - /,"");print;next} f&&/^  [A-Za-z]/{f=0}' /tmp/meta.yaml | paste -sd' ' -)
  echo "depends=$depends"
  echo "provides=$provides"

  # Extract real files.
  rm -rf /tmp/root && mkdir -p /tmp/root
  apk extract --allow-untrusted --destination /tmp/root "$src"
  nfiles=$(find /tmp/root -type f | wc -l)
  echo "extracted files: $nfiles"

  # Build the mkpkg argument list. Only honk core needs arch retag; luci-app
  # is noarch and stays noarch.
  set -- --info "name:$name" --info "version:$version"
  if [ "$arch" = "aarch64_generic" ]; then
    set -- "$@" --info "arch:aarch64_cortex-a73"
  else
    set -- "$@" --info "arch:$arch"
  fi
  [ -n "$desc" ]     && set -- "$@" --info "description:$desc"
  [ -n "$lic" ]      && set -- "$@" --info "license:$lic"
  [ -n "$origin" ]   && set -- "$@" --info "origin:$origin"
  [ -n "$maint" ]    && set -- "$@" --info "maintainer:$maint"
  [ -n "$url" ]      && set -- "$@" --info "url:$url"
  [ -n "$depends" ]  && set -- "$@" --info "depends:$depends"
  [ -n "$provides" ] && set -- "$@" --info "provides:$provides"

  # Maintainer scripts (pre/post install/upgrade/deinstall).
  for s in pre-install post-install pre-upgrade post-upgrade pre-deinstall post-deinstall; do
    sf="/tmp/script-$s"
    yaml_block /tmp/meta.yaml "$s" "$sf"
    if [ -s "$sf" ]; then
      set -- "$@" --script "$s:$sf"
      echo "  script: $s ($(wc -l < "$sf") lines)"
    fi
  done

  # Filename must be name-version.apk: apk resolves the download URL from the
  # index as name-version.apk, so an -a73 suffix breaks installs with 404.
  # The a73 arch is carried in the index metadata, not in the filename.
  out="$OUTDIR/${name}-${version}.apk"
  apk mkpkg --sign-key /key.pem "$@" --files /tmp/root --output "$out"
  echo "built $out ($(wc -c <"$out") bytes)"

  # Self-check: signature, arch, file count.
  apk verify --keys-dir /tmp/keys "$out" >/dev/null && echo "  VERIFY OK"
  newarch=$(apk adbdump --format=yaml "$out" | sed -n 's/^  arch: //p' | head -1)
  echo "  new arch: $newarch"
  rm -rf /tmp/chk && mkdir /tmp/chk
  apk extract --allow-untrusted --destination /tmp/chk "$out"
  newn=$(find /tmp/chk -type f | wc -l)
  echo "  files: $newn (was $nfiles)"
  [ "$newn" = "$nfiles" ] || { echo "file count mismatch!" >&2; exit 1; }
done

# Build a signed index.
cd "$OUTDIR"
apk mkndx --allow-untrusted --sign-key /key.pem --output packages.adb *.apk
echo "=== RETAG DONE ==="
ls -la "$OUTDIR"
