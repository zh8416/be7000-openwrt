#!/bin/sh
# Repackage MinimaxFlora's luci-app-adguardhome v1.1.2 release APKs with our
# own APK key, so the build can stage them in the offline feed and flash them
# into the factory image. The upstream release is noarch and already contains
# /usr/share/AdGuardHome/update_core.sh, unlike the official LuCI package.
set -eu

: "${SIGN_KEY:?}"
out=${1:?usage: minimax-adg.sh OUTPUT_DIR}
base=https://github.com/MinimaxFlora/luci-app-adguardhome/releases/download/v1.1.2
mkdir -p "$out"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

curl --retry 4 -fsSL "$base/luci-app-adguardhome-1.1.2-r1.apk" \
    -o "$tmp/app.apk"
curl --retry 4 -fsSL "$base/luci-i18n-adguardhome-zh-cn-1.1.2-r1.apk" \
    -o "$tmp/zh-cn.apk"

mkdir -p "$tmp/keys"
openssl pkey -in "$SIGN_KEY" -pubout -out "$tmp/keys/feed.pem" 2>/dev/null

yaml_scalar() {
    sed -n "s/^  $2: //p" "$1" | head -1
}

yaml_list() {
    awk -v key="$2" '
        $0 ~ "^  " key ":" { inblock=1; next }
        inblock && /^    - / { sub(/^    - /, ""); print; next }
        inblock && /^  [A-Za-z]/ { inblock=0 }
    ' "$1" | paste -sd' ' -
}

# Extract a YAML block scalar under the top-level scripts: key.
yaml_block() {
    awk -v key="$2" '
        $0 ~ "^  " key ": " { inblock=1; next }
        inblock {
            if ($0 ~ /^  [A-Za-z][A-Za-z-]*:/ || $0 ~ /^[A-Za-z_]/) { inblock=0; next }
            line=$0; sub(/^    /, "", line)
            print line
        }
    ' "$1" > "$3"
}

for src in "$tmp/app.apk" "$tmp/zh-cn.apk"; do
    apk adbdump --format=yaml "$src" > "$tmp/meta.yaml"
    name=$(yaml_scalar "$tmp/meta.yaml" name)
    version=$(yaml_scalar "$tmp/meta.yaml" version)
    arch=$(yaml_scalar "$tmp/meta.yaml" arch)
    [ "$arch" = noarch ] || {
        echo "unexpected arch $arch for $name" >&2
        exit 1
    }
    desc=$(yaml_scalar "$tmp/meta.yaml" description)
    lic=$(yaml_scalar "$tmp/meta.yaml" license)
    origin=$(yaml_scalar "$tmp/meta.yaml" origin)
    maint=$(yaml_scalar "$tmp/meta.yaml" maintainer)
    url=$(yaml_scalar "$tmp/meta.yaml" url)
    depends=$(yaml_list "$tmp/meta.yaml" depends)
    provides=$(yaml_list "$tmp/meta.yaml" provides)

    rm -rf "$tmp/root"
    mkdir -p "$tmp/root"
    apk extract --allow-untrusted --destination "$tmp/root" "$src"
    # The firmware build runs as root; normalize owners in case a local
    # non-root invocation is used for verification.
    if [ "$(id -u)" = 0 ]; then
        chown -R 0:0 "$tmp/root"
    fi

    set -- --info "name:$name" --info "version:$version" --info "arch:noarch"
    [ -n "$desc" ]     && set -- "$@" --info "description:$desc"
    [ -n "$lic" ]      && set -- "$@" --info "license:$lic"
    [ -n "$origin" ]   && set -- "$@" --info "origin:$origin"
    [ -n "$maint" ]    && set -- "$@" --info "maintainer:$maint"
    [ -n "$url" ]      && set -- "$@" --info "url:$url"
    [ -n "$depends" ]  && set -- "$@" --info "depends:$depends"
    [ -n "$provides" ] && set -- "$@" --info "provides:$provides"

    for s in pre-install post-install pre-upgrade post-upgrade pre-deinstall post-deinstall; do
        sf="$tmp/script-$s"
        yaml_block "$tmp/meta.yaml" "$s" "$sf"
        [ -s "$sf" ] && set -- "$@" --script "$s:$sf"
    done

    dest="$out/$name-$version.apk"
    apk mkpkg --sign-key "$SIGN_KEY" "$@" --files "$tmp/root" --output "$dest"
    apk verify --keys-dir "$tmp/keys" "$dest" >/dev/null
    echo "staged $dest"
done

test -f "$out/luci-app-adguardhome-1.1.2-r1.apk"
test -f "$out/luci-i18n-adguardhome-zh-cn-1.1.2-r1.apk"
cd "$out"
apk mkndx --allow-untrusted --sign-key "$SIGN_KEY" --output packages.adb *.apk
apk verify --keys-dir "$tmp/keys" packages.adb >/dev/null
echo 'minimax adguardhome feed ready'
