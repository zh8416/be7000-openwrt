#!/bin/sh
# Probe: inspect an apk v3 package metadata to learn how to retag arch.
# Runs inside alpine:edge with apk-tools installed. Read-only on the package.
set -eu
cd /work

echo "=== apk version ==="
apk --version

for f in /in/*.apk; do
  echo "================ $f ================"
  echo "--- adbdump yaml (metadata) ---"
  apk adbdump --format=yaml "$f" > /tmp/dump.yaml
  wc -l /tmp/dump.yaml
  # Show arch/name/version/depends lines and the top of the yaml
  grep -nE 'arch|name|version|depends|provides|pkgname|^---|^\.|content|data' /tmp/dump.yaml | head -40
  echo "--- first 60 lines of YAML ---"
  head -60 /tmp/dump.yaml
  echo
done
