#!/bin/sh
set -eu

# The build variant is a compile-time define, and a target that does not carry
# it silently takes the #else branch. BrewMDMDaemon shipped for weeks without
# `swiftSettings: variantSwiftSettings`, so every test build's daemon selected
# EndpointUpdateProductionRootSignatureVerifier and refused every test-signed
# manifest. It cost five Apple notarisations to find, because nothing in the
# package, the receipt, the logs or the linked modules disagreed -- the trust
# material was present and correct, it simply was not the material the daemon
# was compiled to consult. See macos-agent#47 and macos-agent#48.
#
# Two independent assertions, because either alone can be satisfied by a build
# that is still wrong:
#
#   manifest  -- every target owning a source with a #if BREWMDM_BUILD_VARIANT_
#                branch must carry variantSwiftSettings, or variantCSettings
#                when that source is C
#   artifact  -- the daemon binary's staging composition must name the verifier
#                the requested variant implies
#
# The artifact assertion is the load-bearing one. The compiled binary is the
# only source of truth about which branch a build actually took; a package
# receipt is a shell string and proves nothing (macos-agent#48).
#
# Usage: check-build-variant-consistency.sh <manifest> [<daemon-binary> <variant>]

fail() {
  echo "build variant consistency policy failed: $1" >&2
  exit 1
}

test "$#" -eq 1 || test "$#" -eq 3 || fail 'usage'
manifest=$1
test -f "$manifest" || fail 'manifest missing'

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

# --- manifest assertion -----------------------------------------------------

# The target block for NAME, from `name: "NAME"` to the closing `        ),`
# that ends it. Deliberately literal: the manifest is hand-written Swift with
# one target per block at a fixed indent, and a parser would be more machinery
# than the property needs.
target_block() {
  awk -v name="$1" '
    $0 ~ ("name: \"" name "\"") { inside = 1 }
    inside { print }
    inside && /^        \),$/ { exit }
  ' "$manifest"
}

variant_sources=$(
  grep -rl 'BREWMDM_BUILD_VARIANT_TEST\|BREWMDM_BUILD_VARIANT_PRODUCTION' \
    "$repo_root/Sources" "$repo_root/Tests" 2>/dev/null || true
)
test -n "$variant_sources" || fail 'no variant-conditional sources found at all'

# Sources/<Target>/… and Tests/<Target>/… name their target by directory. Every
# variant-conditional file in this repository is laid out that way; a target
# whose sources come from elsewhere would need this check extended, which is
# why an unknown target name is a failure rather than a skip.
target_names() {
  sed -E -e "s|^$repo_root/||" -e 's|^(Sources\|Tests)/([^/]+)/.*$|\2|' | sort -u
}
targets=$(printf '%s\n' "$variant_sources" | target_names)
c_targets=$(printf '%s\n' "$variant_sources" | sed -n '/\.[ch]$/p' | target_names)

for target in $targets; do
  block=$(target_block "$target")
  test -n "$block" || fail "no target block named $target"
  setting='swiftSettings: variantSwiftSettings'
  if printf '%s\n' "$c_targets" | grep -Fxq "$target"; then
    setting='cSettings: variantCSettings'
  fi
  printf '%s\n' "$block" | grep -Fq "$setting" \
    || fail "$target compiles a #if BREWMDM_BUILD_VARIANT_ branch without $setting"
done

echo "build variant manifest policy passed ($(printf '%s\n' "$targets" | tr '\n' ' '))"

test "$#" -eq 3 || exit 0

# --- artifact assertion -----------------------------------------------------

binary=$2
variant=$3
test -f "$binary" || fail 'daemon binary missing'

case "$variant" in
  test) expected=EndpointUpdateTestRootSignatureVerifier ;;
  production) expected=EndpointUpdateProductionRootSignatureVerifier ;;
  *) fail 'variant must be test or production' ;;
esac

# The verifier reaches the binary only as a generic argument of the staging
# composition's type metadata, so the symbol is mangled and a literal grep for
# the type name finds nothing -- which is exactly how the wrong verifier went
# unnoticed through four rounds of symbol-table inspection. Demangle first.
composition=$(
  nm -a "$binary" 2>/dev/null \
    | awk '{ print $NF }' \
    | grep '^_\$s' \
    | grep 'StagingComposition' \
    | xcrun swift-demangle 2>/dev/null \
    | grep -o 'EndpointUpdate\(Test\|Production\)RootSignatureVerifier' \
    | sort -u
)

test -n "$composition" \
  || fail 'no staging composition specialisation found in the daemon binary'
test "$composition" = "$expected" \
  || fail "daemon staging composition uses $composition, expected $expected for variant $variant"

echo "build variant artifact policy passed ($expected)"
