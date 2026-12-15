set -eu
apk add -q --no-cache apk-tools openssl squashfs-tools

mkdir -p /tmp/keys
openssl ec -in /key.pem -pubout -out /tmp/keys/feed.pem 2>/dev/null

cd /work

# ---- PART A: what archs does the shipping firmware accept? ----
if [ -f /firmware/sysupgrade.bin ]; then
  echo "================ PART A: firmware /etc/apk/arch ================"
  # sysupgrade.bin is a FIT image; the squashfs rootfs is appended after the FIT header.
  # Try unsquashfs with offset detection via grep for 'hsqs' magic.
  off=$(grep -abo 'hsqs' /firmware/sysupgrade.bin | head -1 | cut -d: -f1 || true)
  echo "squashfs magic offset: ${off:-none}"
  if [ -n "$off" ]; then
    rm -rf /tmp/sq && mkdir /tmp/sq
    if unsquashfs -o "$off" -d /tmp/sq /firmware/sysupgrade.bin 'etc/apk/arch' >/tmp/unsq.log 2>&1; then
      echo "--- /etc/apk/arch in firmware ---"
      cat /tmp/sq/etc/apk/arch 2>/dev/null || echo "(no arch file extracted)"
    else
      echo "unsquashfs failed:"; tail -5 /tmp/unsq.log
    fi
  fi
fi

# ---- PART B: extract -> mkpkg retag -> verify ----
for src in /in/*.apk; do
  base=$(basename "$src")
  echo "================ PART B: $base ================"
  apk adbdump --format=yaml "$src" > /tmp/meta.yaml
  name=$(sed -n 's/^  name: //p' /tmp/meta.yaml | head -1)
  version=$(sed -n 's/^  version: //p' /tmp/meta.yaml | head -1)
  echo "name=$name version=$version"

  rm -rf /tmp/root && mkdir -p /tmp/root
  apk extract --allow-untrusted --destination /tmp/root "$src"
  echo "extracted files: $(find /tmp/root -type f | wc -l)"

  # collect scripts that upstream apk stored as package scripts
  echo "--- package scripts in dump ---"
  grep -nE '^  (scripts|triggers):|post-install|pre-install|post-upgrade|pre-upgrade|pre-deinstall|post-deinstall' /tmp/meta.yaml | head -20 || true
  echo "--- conffiles marker files ---"
  find /tmp/root -path '*packages/*.conffiles*' | head -10

  set -- --info "name:$name" --info "version:$version" \
         --info "arch:aarch64_cortex-a73" --info "origin:$name"
  desc=$(sed -n 's/^  description: //p' /tmp/meta.yaml | head -1)
  [ -n "$desc" ] && set -- "$@" --info "description:$desc"
  lic=$(sed -n 's/^  license: //p' /tmp/meta.yaml | head -1)
  [ -n "$lic" ] && set -- "$@" --info "license:$lic"
  url=$(sed -n 's/^  url: //p' /tmp/meta.yaml | head -1)
  [ -n "$url" ] && set -- "$@" --info "url:$url"
  depends=$(awk '/^  depends: #/{f=1;next} f&&/^  - /{print;next} f{f=0}' /tmp/meta.yaml | sed 's/^  - //' | paste -sd' ' -)
  echo "depends=$depends"
  [ -n "$depends" ] && set -- "$@" --info "depends:$depends"

  out="/work/${name}-${version}-a73.apk"
  apk mkpkg --sign-key /key.pem "$@" --files /tmp/root --output "$out"
  echo "built $out ($(wc -c <"$out") bytes)"
  apk verify --keys-dir /tmp/keys "$out" && echo "VERIFY OK"
  echo -n "new arch: "; apk adbdump --format=yaml "$out" | sed -n 's/^  arch: //p' | head -1
  rm -rf /tmp/chk && mkdir /tmp/chk
  apk extract --allow-untrusted --destination /tmp/chk "$out"
  echo "new files: $(find /tmp/chk -type f | wc -l)"
done
echo "=== ALL DONE ==="
