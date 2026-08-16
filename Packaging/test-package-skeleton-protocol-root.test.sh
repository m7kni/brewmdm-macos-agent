#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-package-skeleton-protocol-root.XXXXXX")
case "$temporary_root" in
    "${TMPDIR:-/tmp}"/brewmdm-package-skeleton-protocol-root.*) ;;
    *) echo 'unexpected temporary path' >&2; exit 1 ;;
esac
trap 'status=$?; rm -rf -- "$temporary_root"; exit "$status"' EXIT HUP INT TERM

selection=$(/usr/bin/sed -n '/^protocol_checkout=/{p;q;}' "$repo_root/Packaging/test-package-skeleton.sh")
test "$(printf '%s\n' "$selection" | /usr/bin/wc -l | /usr/bin/tr -d ' ')" = 1

fixture_root="$temporary_root/fixture"
mkdir -p "$fixture_root/Scripts"
resolver="$fixture_root/Scripts/resolve-protocol-root.sh"
printf '%s\n' '#!/bin/sh' 'exit 71' > "$resolver"
chmod 755 "$resolver"

expected_root="$temporary_root/already-resolved-protocol"
actual=$(
    BREWMDM_PROTOCOL_ROOT="$expected_root" \
    repo_root="$fixture_root" \
        /bin/sh -eu -c "$selection
printf '%s\n' \"\$protocol_checkout\""
)
test "$actual" = "$expected_root"

printf '%s\n' '#!/bin/sh' "printf '%s\\n' '$expected_root'" > "$resolver"
actual=$(
    unset BREWMDM_PROTOCOL_ROOT
    repo_root="$fixture_root" \
        /bin/sh -eu -c "$selection
printf '%s\n' \"\$protocol_checkout\""
)
test "$actual" = "$expected_root"

echo 'package skeleton protocol root selection tests passed'
