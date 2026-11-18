#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
version="$(sed -nE "s/^[[:space:]]*just-version: '([0-9]+\.[0-9]+\.[0-9]+)'[[:space:]]*$/\1/p" .github/workflows/ci.yml | sort -u)"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    printf 'Expected one just version in .github/workflows/ci.yml\n' >&2
    exit 1
fi

tool_dir="${XDG_CACHE_HOME:-$HOME/.cache}/brewmdm-macos-agent/cursor/just-$version"
export PATH="$tool_dir:$PATH"

if [[ "${1:-}" != --install ]]; then
    if [[ "$(just --version)" != "just $version" ]]; then
        printf 'Run just cloud-bootstrap to install just %s\n' "$version" >&2
        exit 1
    fi
    exec just "$@"
fi

if [[ "$(just --version)" == "just $version" ]]; then
    exit 0
fi

case "$(uname -s)/$(uname -m)" in
    Linux/x86_64) arch=x86_64 ;;
    Linux/aarch64) arch=aarch64 ;;
    *) printf 'Cursor bootstrap requires Linux amd64 or arm64\n' >&2; exit 1 ;;
esac

mkdir -p "$tool_dir"
stage="$(mktemp -d "$tool_dir/install.XXXXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
cd "$stage"

release="https://github.com/casey/just/releases/download/$version"
archive="just-$version-$arch-unknown-linux-musl.tar.gz"
download() {
    curl -q --fail --silent --show-error --location --retry 2 \
        --proto '=https' --proto-redir '=https' --output "$1" "$release/$1"
}

download SHA256SUMS
checksum="$(awk -v archive="$archive" '$2 == archive || $2 == "*" archive { print $1 }' SHA256SUMS)"
[[ "$checksum" =~ ^[0-9a-f]{64}$ ]]
download "$archive"
printf '%s  %s\n' "$checksum" "$archive" | sha256sum --check --strict -
tar -xzf "$archive" just
test "$(./just --version)" = "just $version"
mv -f -- just "$tool_dir/just"
