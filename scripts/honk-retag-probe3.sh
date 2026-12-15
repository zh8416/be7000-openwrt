set -eu
apk add -q --no-cache apk-tools
cd /work
for src in /in/*.apk; do
  echo "================ $(basename "$src") depends/provides/scripts ================"
  apk adbdump --format=yaml "$src" > /tmp/meta.yaml
  echo "--- lines 1-40 raw ---"
  sed -n '1,40p' /tmp/meta.yaml
  echo "--- all script-ish keys ---"
  grep -nEi 'script|trigger|post|pre|conffile|depends|provides|install_if|origin|license|url|maintainer|tag' /tmp/meta.yaml | head -40
done
