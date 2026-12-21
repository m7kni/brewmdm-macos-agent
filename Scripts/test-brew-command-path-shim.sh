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
# Not `! grep`: errexit ignores an inverted status, so that form could never fail.
if grep -En '(^|[[:space:]])(wait|trap|if)[[:space:]]' "$launcher_template"; then
  echo 'the brew launcher must not wait, trap or branch' >&2
  exit 1
fi

native="$temporary_root/native-brew"
observer="$temporary_root/observer-is-absent"
active="$temporary_root/brew"
tombstone="$temporary_root/brew.tombstone"
printf '%s\n' '#!/bin/sh' 'printf "NATIVE:%s:%s\\n" "$1" "$2"' 'exit 73' >"$native"
chmod 0755 "$native"
cli="$temporary_root/brewmdm-cli"
printf '%s\n' '#!/bin/sh' 'printf "%s\n" "$@" > "${0%/*}/cli-arguments"' 'echo "This Homebrew prefix is managed by BrewMDM. Your organisation'"'"'s package policy does not allow this change. Contact your administrator."' 'exit 1' >"$cli"
chmod 0755 "$cli"
sed -e "s#\"/Library/Application Support/BrewMDM/brewmdm-command-observer\"#\"$observer\"#" -e "s#/opt/homebrew/bin/brew#$native#" -e "s#/usr/local/bin/brewmdm#$cli#" "$launcher_template" >"$active"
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

# A mutating command never reaches native brew as the user: native Homebrew
# would fail on the service-owned prefix and advise re-owning it. It goes to
# the signed CLI with the user's arguments unchanged instead.
cat >"$native" <<'EOF'
#!/bin/sh
: > "${0%/*}/native-mutation-attempted"
printf '%s\n' 'Error: the Homebrew prefix is not writable.' 'Native advice: sudo chown -R <user> <prefix>' >&2
exit 1
EOF
chmod 0755 "$native"
# The Bash tombstone case above replaced the active launcher; restore it.
sed -e "s#\"/Library/Application Support/BrewMDM/brewmdm-command-observer\"#\"$observer\"#" -e "s#/opt/homebrew/bin/brew#$native#" -e "s#/usr/local/bin/brewmdm#$cli#" "$launcher_template" >"$active"
chmod 0755 "$active"
for verb in update up upgrade install instal uninstall uninstal remove rm reinstall tap untap cleanup autoremove link ln unlink pin unpin migrate postinstall post_install fetch update-reset services; do
    rm -f -- "$temporary_root/native-mutation-attempted" "$temporary_root/cli-arguments"
    set +e
    mutation_output=$(PATH="$temporary_root:$PATH" brew "$verb" 'fixture tool' 2>&1)
    mutation_status=$?
    set -e
    if [ -e "$temporary_root/native-mutation-attempted" ]; then
        echo "managed brew $verb fell through to native brew instead of the managed CLI" >&2
        exit 1
    fi
    test "$mutation_status" -ne 0
    test "$(cat "$temporary_root/cli-arguments")" = "brew
$verb
fixture tool"
    printf '%s\n' "$mutation_output" | grep -F 'prefix is managed' >/dev/null
    if printf '%s\n' "$mutation_output" | grep -F 'chown' >/dev/null; then
        echo "managed brew $verb printed Homebrew's ownership advice" >&2
        exit 1
    fi
done

# Reads that would take a lock in the managed prefix go to the CLI as well.
for verb in outdated info abv search -S desc deps uses leaves options missing tap-info vulns doctor dr home homepage log source cat livecheck lc bundle exec x version-install update-if-needed; do
    rm -f -- "$temporary_root/native-mutation-attempted" "$temporary_root/cli-arguments"
    PATH="$temporary_root:$PATH" brew "$verb" 'fixture tool' >/dev/null 2>&1 || true
    if [ -e "$temporary_root/native-mutation-attempted" ]; then
        echo "managed brew $verb reached native brew, which cannot lock the managed prefix" >&2
        exit 1
    fi
    test "$(cat "$temporary_root/cli-arguments")" = "brew
$verb
fixture tool"
done

# Reads of local state still run natively as the user.
printf '%s\n' '#!/bin/sh' 'printf "NATIVE:%s:%s\\n" "$1" "$2"' 'exit 0' >"$native"
chmod 0755 "$native"
rm -f -- "$temporary_root/cli-arguments"
test "$(PATH="$temporary_root:$PATH" brew list --versions)" = 'NATIVE:list:--versions'
test ! -e "$temporary_root/cli-arguments"

echo 'Brew command PATH shim static and Bash tombstone tests passed'
