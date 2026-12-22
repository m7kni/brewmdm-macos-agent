#!/bin/sh
set -eu

# Refuse a built product that was not compiled for the requested variant.
#
# Every shipped product links Sources/BrewMDMBuildVariantMarker, which puts one
# marker in the binary. The requested marker must be present and the other one
# absent, so a product without a marker is refused too, and so is a file that
# cannot be read.
#
# Usage: check-product-variant.sh <test|production> <binary>...

fail() {
    echo "check-product-variant: $1" >&2
    exit 65
}

test "$#" -ge 2 || fail 'usage: check-product-variant.sh <test|production> <binary>...'
variant=$1
shift
case "$variant" in
    test) other_variant='production' ;;
    production) other_variant='test' ;;
    *) fail "unknown variant: $variant" ;;
esac

carries_marker() {
    scan_status=0
    /usr/bin/grep -aF "brewmdm-build-variant:$1" "$2" >/dev/null 2>&1 || scan_status=$?
    case "$scan_status" in
        0) return 0 ;;
        1) return 1 ;;
        *) fail "could not read $2 (grep exit $scan_status)" ;;
    esac
}

for binary in "$@"; do
    if carries_marker "$other_variant" "$binary"; then
        fail "${binary##*/} is a $other_variant product, not $variant"
    fi
    if ! carries_marker "$variant" "$binary"; then
        fail "${binary##*/} carries no $variant variant marker"
    fi
done
