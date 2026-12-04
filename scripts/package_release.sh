#!/usr/bin/env bash
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_dir"

version="$(
    sed -nE 's/^[[:space:]]*version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' \
        _meta.lua | head -n 1
)"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "error: _meta.lua version must use X.Y.Z format (got: ${version:-missing})" >&2
    exit 1
fi

archive_path="${1:-dist/artistwallpaper.koplugin-v${version}.zip}"
if [[ "$archive_path" != /* ]]; then
    archive_path="$repo_dir/$archive_path"
fi
if [[ -e "$archive_path" && "${2:-}" != "--force" ]]; then
    echo "error: $archive_path already exists" >&2
    echo "       if v$version is published, bump the version instead of rebuilding it" >&2
    echo "       rebuilding before upload: sh $0 \"${1:-$archive_path}\" --force" >&2
    exit 1
fi
mkdir -p "$(dirname "$archive_path")"

stage_dir="$(mktemp -d)"
cleanup() { rm -rf "$stage_dir"; }
trap cleanup EXIT

plugin_dir="$stage_dir/artistwallpaper.koplugin"
mkdir -p "$plugin_dir/api" "$plugin_dir/composer" "$plugin_dir/data"
cp _meta.lua main.lua config.lua update.lua README.md "$plugin_dir/"
sed '/<!-- strip-for-release:begin/,/<!-- strip-for-release:end -->/d' \
    "$plugin_dir/README.md" > "$plugin_dir/README.md.stripped"
mv "$plugin_dir/README.md.stripped" "$plugin_dir/README.md"
cp api/http.lua api/itunes.lua api/lyrics.lua "$plugin_dir/api/"
cp composer/layout.lua composer/wallpaper.lua "$plugin_dir/composer/"
cp data/artists.json "$plugin_dir/data/"

rm -f "$archive_path"
(
    cd "$stage_dir"
    zip -qr "$archive_path" artistwallpaper.koplugin
)
unzip -tq "$archive_path"

size="$(wc -c < "$archive_path" | tr -d ' ')"
digest="$(shasum -a 256 "$archive_path" | cut -d' ' -f1)"

echo "version=$version"
echo "archive=$archive_path"
echo "size=$size"
echo "sha256=$digest"
echo "digest=sha256:$digest"
