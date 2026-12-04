#!/usr/bin/env bash
# Copy artistwallpaper.koplugin runtime files onto a USB-mounted Kindle.
#
#   sh scripts/deploy_usb.sh /Volumes/Kindle
#   sh scripts/deploy_usb.sh /Volumes/Kindle --fresh
#
# Only runtime files are copied (tests/, scripts/, img/, .git/ stay on host).
# COPYFILE_DISABLE=1 prevents macOS from writing ._ AppleDouble files.
set -euo pipefail

mount=""
fresh=""
for arg in "$@"; do
    case "$arg" in
        --fresh) fresh="--fresh" ;;
        -h|--help) echo "usage: $0 /Volumes/Kindle [--fresh]"; exit 0 ;;
        -*) echo "unknown option: $arg" >&2; exit 2 ;;
        *) mount="$arg" ;;
    esac
done
if [[ -z "$mount" ]]; then
    echo "usage: $0 /Volumes/Kindle [--fresh]" >&2
    exit 2
fi

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
plugins_dir="$mount/koreader/plugins"
dest="$plugins_dir/artistwallpaper.koplugin"
if [[ ! -d "$plugins_dir" ]]; then
    echo "error: $plugins_dir not found — is the Kindle mounted here?" >&2
    exit 1
fi
case "$dest" in
    */koreader/plugins/artistwallpaper.koplugin) ;;
    *) echo "error: refusing to write to $dest" >&2; exit 1 ;;
esac

staging="$plugins_dir/artistwallpaper.koplugin.new"
rm -rf "$staging"
mkdir -p "$staging/api" "$staging/composer" "$staging/data"

files=(
    "_meta.lua"
    "main.lua"
    "config.lua"
    "update.lua"
    "api/http.lua"
    "api/itunes.lua"
    "api/lyrics.lua"
    "composer/layout.lua"
    "composer/wallpaper.lua"
    "data/artists.json"
)

for rel in "${files[@]}"; do
    COPYFILE_DISABLE=1 cp "$repo_dir/$rel" "$staging/$rel"
done

# Strip GitHub-only preview gallery section from packaged README.md
sed '/<!-- strip-for-release:begin/,/<!-- strip-for-release:end -->/d' \
    "$repo_dir/README.md" > "$staging/README.md"

find "$staging" \( -name '._*' -o -name '.DS_Store' \) -delete 2>/dev/null || true

# Verify every copied Lua/JSON file by SHA-256 before swapping
for rel in "${files[@]}"; do
    want="$(shasum -a 256 "$repo_dir/$rel" | cut -d' ' -f1)"
    got="$(shasum -a 256 "$staging/$rel" 2>/dev/null | cut -d' ' -f1)"
    if [[ "$want" != "$got" ]]; then
        echo "error: $rel checksum mismatch after copy — leaving existing plugin untouched" >&2
        rm -rf "$staging"
        exit 1
    fi
done

rm -rf "$dest"
mv "$staging" "$dest"

if [[ "$fresh" == "--fresh" ]]; then
    cache="$mount/koreader/screenshots/artistwallpaper"
    if [[ -d "$cache" ]]; then
        rm -rf "$cache"
        echo "wiped $cache"
    fi
fi

sync
if [[ ! -f "$dest/main.lua" ]]; then
    echo "error: $dest/main.lua missing after swap" >&2
    exit 1
fi
echo "deployed to $dest"
find "$dest" -type f | sort | sed 's|^|  |'
