#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
launcher_template="$repo_root/Resources/BrewCommandPathShim/brew-command-launcher"
tombstone_template="$repo_root/Resources/BrewCommandPathShim/brew-command-tombstone"
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-path-shim.XXXXXX")
case "$temporary_root" in
  "${TMPDIR:-/tmp}"/brewmdm-path-shim.*) ;;
  *) echo 'unexpected temporary path' >&2; exit 1 ;;
esac
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM

test "$(tail -n 1 "$launcher_template")" = 'exec /opt/homebrew/bin/brew "$@"'
test "$(cat "$tombstone_template")" = "#!/bin/sh
exec /opt/homebrew/bin/brew \"\$@\""
! rg -n '(^|[[:space:]])(wait|trap|if|case)[[:space:]]' "$launcher_template"

native="$temporary_root/native-brew"
observer="$temporary_root/observer-is-absent"
active="$temporary_root/brew"
tombstone="$temporary_root/brew.tombstone"
printf '%s\n' '#!/bin/sh' 'printf "NATIVE:%s:%s\\n" "$1" "$2"' 'exit 73' >"$native"
chmod 0755 "$native"
sed -e "s#\"/Library/Application Support/BrewMDM/brewmdm-command-observer\"#\"$observer\"#" -e "s#/opt/homebrew/bin/brew#$native#" "$launcher_template" >"$active"
chmod 0755 "$active"

set +e
active_output=$("$active" first 'two words')
active_status=$?
set -e
test "$active_status" -eq 73
test "$active_output" = 'NATIVE:first:two words'

sed "s#/opt/homebrew/bin/brew#$native#" "$tombstone_template" >"$tombstone"
chmod 0755 "$tombstone"
bash --noprofile --norc -c '
    PATH=$1:$PATH
    export PATH
    brew first >/dev/null
    mv "$2" "$1/brew"
    output=$(brew second)
    status=$?
    test "$status" -eq 73
    test "$output" = "NATIVE:second:"
' bash "$temporary_root" "$tombstone"

echo 'Brew command PATH shim static and Bash tombstone tests passed'
