#!/bin/sh
set -eu

capacity_fail() {
    printf 'ci_disk_capacity: %s\n' "$*" >&2
    exit 1
}

test -n "${HOME:-}" || capacity_fail 'HOME is unset'
test "$HOME" != '/' || capacity_fail 'refusing to operate with HOME=/'
test -n "${RUNNER_NAME:-}" || capacity_fail 'RUNNER_NAME is unset'

cache_slot=${RUNNER_NAME%-*}
case "$cache_slot" in
    ''|*[!A-Za-z0-9._-]*) capacity_fail "invalid runner cache slot: $cache_slot" ;;
esac
case "$RUNNER_NAME" in
    "$cache_slot"-[0-9]*|zoomies-*) ;;
    *) capacity_fail "runner name does not identify a stable slot: $RUNNER_NAME" ;;
esac

# Five GiB leaves room for the private checkout, SwiftPM products and compiler
# scratch after the named reusable cache paths have been removed.
minimum_free_kib=${BREWMDM_CI_MINIMUM_FREE_KIB:-5242880}
case "$minimum_free_kib" in
    ''|*[!0-9]*) capacity_fail "invalid minimum free-space value: $minimum_free_kib" ;;
esac

disk_path=${GITHUB_WORKSPACE:-$HOME}
test -d "$disk_path" || capacity_fail "capacity path does not exist: $disk_path"

available_kib() {
    free_kib=$(df -Pk "$1" 2>/dev/null | awk 'NR == 2 { print $4; exit }') || return 1
    case "$free_kib" in
        ''|*[!0-9]*) return 1 ;;
    esac
    printf '%s\n' "$free_kib"
}

if ! before_free_kib=$(available_kib "$disk_path"); then
    capacity_fail "unable to read free space for $disk_path"
fi
printf 'ci_disk stage=before path=%s available_kib=%s required_free_kib=%s\n' \
    "$disk_path" "$before_free_kib" "$minimum_free_kib"

# The runner account home is retained between JIT jobs. Reclaim only the
# current stable slot's known SwiftPM namespaces; another slot may be building
# concurrently and must retain its scratch directory.
swiftpm_root="$HOME/.brewmdm-swiftpm"
printf 'ci_disk reclaim scope=%s/%s\n' "$swiftpm_root" "$cache_slot"
if test -L "$swiftpm_root"; then
    capacity_fail "refusing symlinked SwiftPM root: $swiftpm_root"
fi
if test -d "$swiftpm_root"; then
    for namespace_path in "$swiftpm_root"/*; do
        if test -L "$namespace_path"; then
            capacity_fail "refusing symlinked SwiftPM namespace: $namespace_path"
        fi
        test -d "$namespace_path" || continue
        case "$namespace_path" in
            "$swiftpm_root"/trusted-main|"$swiftpm_root"/isolated-*) ;;
            *)
                printf 'ci_disk reclaim path=%s action=skip reason=unrecognized-namespace\n' \
                    "$namespace_path"
                continue
                ;;
        esac

        slot_path="$namespace_path/$cache_slot"
        case "$slot_path" in
            "$swiftpm_root"/*/"$cache_slot") ;;
            *) capacity_fail "refusing unexpected SwiftPM slot path: $slot_path" ;;
        esac
        if test -L "$slot_path"; then
            capacity_fail "refusing symlinked SwiftPM slot path: $slot_path"
        fi
        if test -e "$slot_path"; then
            printf 'ci_disk reclaim path=%s action=remove\n' "$slot_path"
            rm -rf -- "$slot_path"
        else
            printf 'ci_disk reclaim path=%s action=absent\n' "$slot_path"
        fi
    done
else
    printf 'ci_disk reclaim path=%s action=absent\n' "$swiftpm_root"
fi

if ! after_free_kib=$(available_kib "$disk_path"); then
    capacity_fail "unable to read free space after reclamation for $disk_path"
fi
printf 'ci_disk stage=after path=%s available_kib=%s required_free_kib=%s\n' \
    "$disk_path" "$after_free_kib" "$minimum_free_kib"

if test "$after_free_kib" -lt "$minimum_free_kib"; then
    capacity_fail "insufficient free space after named reclamation: available_kib=$after_free_kib required_free_kib=$minimum_free_kib path=$disk_path"
fi
printf 'ci_disk_capacity: sufficient free space after named reclamation (available_kib=%s required_free_kib=%s)\n' \
    "$after_free_kib" "$minimum_free_kib"
