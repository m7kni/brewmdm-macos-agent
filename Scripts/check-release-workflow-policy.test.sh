#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
checker="$repo_root/Scripts/check-release-workflow-policy.sh"
workflow="$repo_root/.github/workflows/release-package.yml"
packager="$repo_root/Packaging/build-package.sh"
preinstall="$repo_root/Installer/preinstall"
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-release-workflow-policy.XXXXXX")
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM

expect_failure() {
    name=$1
    candidate_workflow=$2
    candidate_packager=$3
    candidate_preinstall=${4:-$preinstall}
    if [ "$candidate_workflow" != "$workflow" ]; then
        if cmp -s "$workflow" "$candidate_workflow"; then
            echo "release workflow policy mutation made no change: $name" >&2
            exit 1
        fi
    elif [ "$candidate_packager" != "$packager" ]; then
        if cmp -s "$packager" "$candidate_packager"; then
            echo "release workflow policy mutation made no change: $name" >&2
            exit 1
        fi
    elif [ "$candidate_preinstall" != "$preinstall" ]; then
        if cmp -s "$preinstall" "$candidate_preinstall"; then
            echo "release workflow policy mutation made no change: $name" >&2
            exit 1
        fi
    else
        echo "release workflow policy mutation has no candidate: $name" >&2
        exit 1
    fi
    if "$checker" "$candidate_workflow" "$candidate_packager" "$candidate_preinstall" \
        >"$temporary_root/$name.stdout" 2>"$temporary_root/$name.stderr"; then
        echo "release workflow policy unexpectedly accepted $name" >&2
        exit 1
    fi
    test ! -s "$temporary_root/$name.stdout"
    # The message names the line of the rule that refused the workflow.
    if ! grep -Eqx 'restricted release workflow policy failed: Scripts/check-release-workflow-policy\.sh line [1-9][0-9]*' \
        "$temporary_root/$name.stderr" || test "$(wc -l <"$temporary_root/$name.stderr")" -ne 1; then
        echo "release workflow policy did not name the rule that refused $name" >&2
        exit 1
    fi
}

# The tailscale action always passes a bare --accept-routes, and the client
# refuses a flag given twice, so repeating it in args fails every join (run
# 50982780446). The step after the join turns routes off instead.
if grep -Eq '^ +args:.*--accept-routes' "$workflow"; then
    echo 'release workflow repeats --accept-routes, which the tailscale action already passes' >&2
    exit 1
fi

# macOS sh is bash 3.2, which drops a backslash and the newline after it while it
# reads a command substitution, even inside a quoted here-document. Expected text
# with a continued line then never matches there, though it does on Linux.
if grep -nE '\$\([^)]*<<' "$checker" >&2; then
    echo 'release workflow policy reads a here-document inside $(...), which macOS sh alters' >&2
    exit 1
fi

"$checker" "$workflow" "$packager" "$preinstall"

# Execute the workflow's reachability step as Bash sees it, before any checkout
# is available. It is the fifth step: the four before it mask the route, join the
# tailnet, drop its routes and name OpenBao, need a real hosted Mac and are pinned whole by the checker. Run
# no other workflow code. Model GitHub's default success gate with a marker in
# place of all downstream signing work; cleanup can still run on GitHub.
# Reject step metadata that would invalidate that model.
#
# The scanner is POSIX awk only (no gawk extensions, no \047 escapes, no
# regular-expression intervals), so a Linux runner's awk and the macOS awk
# accept exactly the same structural set. Every line of the steps section
# outside a literal `run: |` body must match one allowed shape; anything else
# (explicit YAML tags, anchors, aliases, quoted keys, flow mappings, unknown
# keys) fails closed, so there is no per-adapter parse difference to exploit.
# The only step permitted to run after a failure is the one whose complete text
# equals the pinned cleanup step below; its name alone never earns the exception.
cleanup_pin="$temporary_root/cleanup-step.pinned"
cat >"$cleanup_pin" <<'PIN'
      - name: Remove signing material
        if: always()
        shell: bash
        run: |
          signing_keychain="$RUNNER_TEMP/brewmdm-signing/release.keychain-db"
          previous_list="$RUNNER_TEMP/previous-keychain-search-list"
          if [ -s "$previous_list" ]; then
            # shellcheck disable=SC2046 # intentional split: multiple paths
            security list-keychains -d user -s $(cat "$previous_list") || true
            rm -f -- "$previous_list"
          fi
          security delete-keychain "$signing_keychain" >/dev/null 2>&1 || true
          rm -rf -- "$RUNNER_TEMP/brewmdm-signing"
PIN
extract_release_preflight() {
    /usr/bin/awk -v q="'" -v cleanup_out="$2" '
    function flush() {
        if (cur != "") {
            sub(/\n+$/, "", cur)
            if (always) { printf "%s\n", cur > cleanup_out; cleanups++ }
        }
        cur = ""; always = 0
    }
    function bad_value(v) { return v ~ /^[!&*]/ }
    /^  package:$/ { package_job = 1; next }
    package_job && /^  [^ ]/ { exit_now = 1 }
    exit_now { next }
    package_job && /^    steps:$/ { steps = 1; next }
    !steps { next }
    block && (/^          / || /^$/) { cur = cur $0 "\n"; if (step == 5 && run) print substr($0, 11); next }
    { block = 0 }
    /^ *#/ { cur = cur $0 "\n"; next }
    /^      - name: [A-Za-z]/ {
        flush(); step++; run = 0; mapping = 0
        if (step == 1 && $0 != "      - name: Mask the private route") bad = 1
        if (step == 2 && $0 != "      - name: Join the tailnet as a short-lived node") bad = 1
        if (step == 3 && $0 != "      - name: Drop tailnet routes and DNS") bad = 1
        if (step == 4 && $0 != "      - name: Name OpenBao in the hosts file") bad = 1
        if (step == 5 && $0 != "      - name: Preflight OpenBao reachability") bad = 1
        cur = $0 "\n"; next
    }
    /^        (env|with):$/ { mapping = 1; cur = cur $0 "\n"; next }
    mapping && /^          [A-Za-z_][A-Za-z0-9_-]*: / {
        v = $0; sub(/^ *[A-Za-z0-9_-]*: /, "", v)
        if (bad_value(v)) bad = 1
        if (v == "|" || v == "|-") block = 1
        cur = cur $0 "\n"; next
    }
    /^        (id|if|shell|timeout-minutes|uses): [^ ]/ {
        mapping = 0
        v = $0; sub(/^ *[a-z-]*: /, "", v)
        if (bad_value(v) || substr(v, 1, 1) == "\"" || substr(v, 1, 1) == q) bad = 1
        if ($0 ~ /^        if:/) {
            if ($0 == "        if: always()") always = 1
            else if ($0 != "        if: inputs.build_variant == " q "production" q &&
                     $0 != "        if: inputs.build_variant == " q "test" q) bad = 1
        }
        if ($0 ~ /^        shell:/ && $0 != "        shell: bash") bad = 1
        if (step == 5 && $0 == "        shell: bash") bash_shell = 1
        cur = cur $0 "\n"; next
    }
    /^        run: [^|>!&*"]/ && substr($0, 14, 1) != q {
        mapping = 0
        if (step == 5) bad = 1
        cur = cur $0 "\n"; next
    }
    /^        run: \|$/ {
        mapping = 0; block = 1; run = 1
        cur = cur $0 "\n"; next
    }
    /^$/ { cur = cur $0 "\n"; next }
    { bad = 1 }
    END { flush(); if (bad || !bash_shell || !run || step < 6 || cleanups != 1) exit 1 }
' "$1"
}
scan() { extract_release_preflight "$1" "$temporary_root/scan-cleanup.out"; }
if ! extract_release_preflight "$workflow" "$temporary_root/cleanup-step.actual" >"$temporary_root/preflight.bash"; then
    echo 'could not model the release preflight and downstream success gate' >&2
    exit 1
fi
# The one step allowed to run after a failure is pinned by its whole text, not
# its name: a changed cleanup command, or a new always() step, must be refused.
if ! cmp -s "$cleanup_pin" "$temporary_root/cleanup-step.actual"; then
    echo 'release cleanup step differs from the pinned cleanup body' >&2
    exit 1
fi
# Each mutation is valid YAML (or a real behaviour change) outside the scanner's
# restricted syntax and must be refused, identically on every awk.
reject_mutation() {
    mutation_name=$1
    mutation_perl=$2
    perl -0pe "$mutation_perl" "$workflow" >"$temporary_root/$mutation_name.yml"
    if cmp -s "$workflow" "$temporary_root/$mutation_name.yml"; then
        echo "release preflight scanner mutation made no change: $mutation_name" >&2
        exit 1
    fi
    if scan "$temporary_root/$mutation_name.yml" >/dev/null 2>&1 \
        && cmp -s "$cleanup_pin" "$temporary_root/scan-cleanup.out"; then
        echo "release preflight scanner accepted $mutation_name" >&2
        exit 1
    fi
}
reject_mutation quoted-step-key 's/^(        )if: (always\(\))$/$1"if": $2/m'
reject_mutation tagged-step-key 's/^(        )if: (always\(\))$/$1!!str if: $2/m'
reject_mutation tagged-if-value 's/^(        if: )(always\(\))$/$1!!str $2/m'
reject_mutation tagged-run-value 's/^(        run: )\|$/$1!!str |/m'
reject_mutation tagged-name 's/^(      - name: )(Remove signing material)$/$1!!str $2/m'
reject_mutation anchored-step 's/^(        shell: bash)$/$1 \&anchor/m'
reject_mutation always-on-other-step 's/^(      - name: Upload protected package artifacts\n)/$1        if: always()\n/m'
reject_mutation cleanup-command-changed 's/security delete-keychain "\$signing_keychain" >\/dev\/null 2>&1 \|\| true/true/'
reject_mutation cleanup-command-appended 's/(rm -rf -- "\$RUNNER_TEMP\/brewmdm-signing")/$1\n          echo extra/'
reject_mutation cleanup-renamed-keeps-always 's/- name: Remove signing material/- name: Remove signing material (renamed)/'
preflight_shell=$(command -v bash)
# Exercise just the profile selector from the signing step with inert values.
# Stop before the release key selection, file writes and signing tools.
selector="$temporary_root/select-profile.bash"
sed -n '/^          test -n "$BREWMDM_SIGNING_CERTIFICATES_PASSWORD"$/,/^          test -n "$BREWMDM_NOTARY_KEY_BASE64"$/p' "$workflow" > "$selector"
cat >> "$selector" <<'EOF'
if [ "$1" != refuse ]; then test "$daemon_profile_base64" = "$1"; fi
EOF
select_profile() {
    env -i BREWMDM_SIGNING_CERTIFICATES_PASSWORD=fixture BREWMDM_NOTARY_KEY_BASE64=fixture \
        BREWMDM_BUILD_VARIANT="$1" BREWMDM_DAEMON_PROVISIONING_PROFILE_BASE64="$2" \
        BREWMDM_PRODUCTION_DAEMON_PROVISIONING_PROFILE_BASE64="$3" \
        "$preflight_shell" --noprofile --norc -eu "$selector" "$4"
}
select_profile production test-profile production-profile production-profile
select_profile test test-profile production-profile test-profile
select_profile test test-profile '' test-profile
select_profile production '' production-profile production-profile
if select_profile test '' production-profile refuse ||
    select_profile production test-profile '' refuse ||
    select_profile unknown test-profile production-profile refuse; then
    echo 'release profile selector accepted a fallback' >&2
    exit 1
fi
printf '%s\n' 'release profiles: selected by variant and refused missing profiles'

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/BREWMDM_PRODUCTION_DAEMON_PROVISIONING_PROFILE_BASE64/BREWMDM_DAEMON_PROVISIONING_PROFILE_BASE64/g' "$temporary_root/workflow.yml"
expect_failure production-uses-test-profile "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/\$BREWMDM_DAEMON_PROVISIONING_PROFILE_BASE64/\$BREWMDM_PRODUCTION_DAEMON_PROVISIONING_PROFILE_BASE64/g' "$temporary_root/workflow.yml"
expect_failure test-uses-production-profile "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/^          test -n "\$daemon_profile_base64"\n//m' "$temporary_root/workflow.yml"
expect_failure missing-profile-check "$temporary_root/workflow.yml" "$packager"

mkdir "$temporary_root/probe-bin"
cat >"$temporary_root/probe-bin/curl" <<'EOF'
#!/bin/sh
for url do :; done
case "$url" in
    https://*/v1/sys/health) ;;
    *) exit 2 ;;
esac
host=${url#https://}
printf '%s\n' "${host%/v1/sys/health}" > "$HOME/probed-host"
printf '000'
exit 7
EOF
chmod +x "$temporary_root/probe-bin/curl"

preflight_status=0
if (
    cd "$temporary_root"
    # The deadline applies to the real step body, not a separate fixture script.
    exec perl -e 'alarm 60; exec @ARGV or die "exec preflight: $!"' \
        env -i HOME="$temporary_root" PATH="$temporary_root/probe-bin" RUNNER_NAME=synthetic-signing-slot \
        BAO_ADDR=https://openbao.example.test \
        "$preflight_shell" --noprofile --norc -e -o pipefail preflight.bash
) >"$temporary_root/preflight.log" 2>&1; then
    touch "$temporary_root/signing-started"
else
    preflight_status=$?
fi
if [ -e "$temporary_root/signing-started" ]; then
    echo 'release preflight let downstream signing work start after an unreachable probe' >&2
    exit 1
fi
if [ "$preflight_status" -ne 1 ] || [ "$(cat "$temporary_root/probed-host")" != openbao.example.test ] ||
    ! grep -Fq "cause=unreachable-host runner=synthetic-signing-slot host=$(cat "$temporary_root/probed-host") curl_exit=7" \
        "$temporary_root/preflight.log"; then
    echo "expected the unreachable release preflight to fail with runner and host (exit $preflight_status)" >&2
    exit 1
fi
printf '%s\n' 'release preflight: failed within 60s, named synthetic-signing-slot and the probed host, and did not start downstream signing'

# Run the mask and hosts steps of each job with inert commands. A public log must
# show the OpenBao host, the tailnet name and the resolved address only as mask
# commands. The first two come before the join, because the tailscale action
# prints the tailnet name on macOS. A missing or odd address must stop the job.
mkdir "$temporary_root/hosts-bin"
cat >"$temporary_root/hosts-bin/sudo" <<'EOF'
#!/bin/sh
if [ "$1" = tee ]; then
    while read -r line; do printf '%s\n' "$line" >> "$HOME/hosts-entry"; done
fi
EOF
cat >"$temporary_root/hosts-bin/tailscale" <<'EOF'
#!/bin/sh
printf '192.0.2.10\n'
EOF
chmod +x "$temporary_root/hosts-bin/sudo" "$temporary_root/hosts-bin/tailscale"
run_step() {
    /usr/bin/awk -v job="  $1:" -v name="      - name: $2" '
        $0 == job { on = 1; next }
        on && /^  [^ #]/ { exit }
        on && $0 == name { step = 1; next }
        step && /^$/ { exit }
        step && /^        run: \|$/ { run = 1; next }
        run { print substr($0, 11) }
    ' "$workflow" >"$temporary_root/step.bash"
    test -s "$temporary_root/step.bash" || return 2
    env -i HOME="$temporary_root" PATH="$temporary_root/hosts-bin" BAO_ADDR="$3" \
        "$preflight_shell" --noprofile --norc -e -o pipefail "$temporary_root/step.bash" \
        </dev/null >"$temporary_root/step.log" 2>&1
}
for job in package production-signing-preflight; do
    if ! run_step "$job" 'Mask the private route' https://openbao.example.test ||
        [ "$(cat "$temporary_root/step.log")" != '::add-mask::openbao.example.test
::add-mask::example.test' ]; then
        echo "release job $job does not mask the OpenBao host and the tailnet name" >&2
        exit 1
    fi
    for address in '' http://openbao.example.test https://openbao 'https://openbao.example.test/v1' 'https://a b.test'; do
        if run_step "$job" 'Mask the private route' "$address" ||
            ! grep -Fq 'secret BAO_ADDR is missing' "$temporary_root/step.log"; then
            echo "release job $job accepted a bad OpenBao address" >&2
            exit 1
        fi
    done
    rm -f -- "$temporary_root/hosts-entry"
    if ! run_step "$job" 'Name OpenBao in the hosts file' https://openbao.example.test ||
        [ "$(cat "$temporary_root/step.log")" != '::add-mask::192.0.2.10' ] ||
        [ "$(cat "$temporary_root/hosts-entry")" != '192.0.2.10 openbao.example.test' ]; then
        echo "release job $job does not mask the OpenBao address or name the host" >&2
        exit 1
    fi
done
printf '%s\n' 'release private route: masked before the join, and a missing address is refused'

# Exercise Packaging/check-production-signing-profile.py directly with synthetic
# inputs: it must read BAO_ADDR from the environment, keep it (and OIDC tokens)
# out of child process environments, never print it, and fail closed when it
# is missing or not https://host.
mkdir "$temporary_root/preflight-py-bin"
cat >"$temporary_root/preflight-py-bin/curl" <<'EOF'
#!/bin/sh
if [ "${BAO_ADDR+set}" = set ] || [ "${ACTIONS_ID_TOKEN_REQUEST_URL+set}" = set ] ||
    [ "${ACTIONS_ID_TOKEN_REQUEST_TOKEN+set}" = set ]; then
    : > "$HOME/preflight-curl-env-leak"
fi
url=$(/usr/bin/awk '/^url = "/ { sub(/^url = "/, ""); sub(/"$/, ""); print; exit }')
printf '%s\n' "$url" >> "$HOME/preflight-curl-urls"
case "$url" in
    https://token.example.test/*)
        printf '{"value":"fixture-jwt"}\n200'
        ;;
    */v1/auth/gha/login)
        printf '{"auth":{"client_token":"fixture-bao-token"}}\n200'
        ;;
    */v1/secret/data/brewmdm/macos-agent)
        printf '{"data":{"data":{"BREWMDM_PRODUCTION_DAEMON_PROVISIONING_PROFILE_BASE64":"aGVsbG8="}}}\n200'
        ;;
    *)
        printf '000'
        exit 7
        ;;
esac
EOF
chmod +x "$temporary_root/preflight-py-bin/curl"
run_preflight_py() {
    (
        cd "$repo_root"
        if [ "$1" = unset ]; then
            env -i HOME="$temporary_root" PATH="$temporary_root/preflight-py-bin:/usr/bin:/bin" \
                ACTIONS_ID_TOKEN_REQUEST_URL=https://token.example.test/oidc \
                ACTIONS_ID_TOKEN_REQUEST_TOKEN=fixture-oidc-token \
                python3 -I -B -S Packaging/check-production-signing-profile.py
        else
            env -i HOME="$temporary_root" PATH="$temporary_root/preflight-py-bin:/usr/bin:/bin" \
                ACTIONS_ID_TOKEN_REQUEST_URL=https://token.example.test/oidc \
                ACTIONS_ID_TOKEN_REQUEST_TOKEN=fixture-oidc-token \
                BAO_ADDR="$1" \
                python3 -I -B -S Packaging/check-production-signing-profile.py
        fi
    ) >"$temporary_root/preflight-py.log" 2>&1
}
for valid_addr in https://openbao.example.test https://vault-alt.example.test; do
    rm -f -- "$temporary_root/preflight-curl-urls" "$temporary_root/preflight-curl-env-leak"
    if run_preflight_py "$valid_addr"; then
        echo "preflight script unexpectedly passed with synthetic non-CMS profile for $valid_addr" >&2
        exit 1
    fi
    if [ -e "$temporary_root/preflight-curl-env-leak" ]; then
        echo "preflight script leaked BAO_ADDR or OIDC env into curl child process" >&2
        exit 1
    fi
    expected_urls="https://token.example.test/oidc?audience=https%3A%2F%2F${valid_addr#https://}
${valid_addr}/v1/auth/gha/login
${valid_addr}/v1/secret/data/brewmdm/macos-agent"
    if [ "$(cat "$temporary_root/preflight-curl-urls")" != "$expected_urls" ]; then
        echo "preflight script did not request expected URLs for $valid_addr" >&2
        exit 1
    fi
    if grep -Fq "${valid_addr#https://}" "$temporary_root/preflight-py.log"; then
        echo "preflight script printed BAO_ADDR in output" >&2
        exit 1
    fi
done
nl_addr=$(printf 'https://openbao.example.test\nx')
nl_addr=${nl_addr%x}
for invalid_addr in unset '' http://openbao.example.test https://openbao \
    'https://openbao.example.test/v1' 'https://openbao.example.test/' \
    'https://openbao.example.test:8200' 'https://user@openbao.example.test' \
    'https://a b.test' "$nl_addr"
do
    rm -f -- "$temporary_root/preflight-curl-urls" "$temporary_root/preflight-curl-env-leak"
    if run_preflight_py "$invalid_addr"; then
        echo "preflight script accepted invalid BAO_ADDR" >&2
        exit 1
    fi
    if [ -e "$temporary_root/preflight-curl-urls" ]; then
        echo "preflight script invoked curl for invalid BAO_ADDR" >&2
        exit 1
    fi
    if grep -Fq 'openbao' "$temporary_root/preflight-py.log" ||
        grep -Fq 'a b.test' "$temporary_root/preflight-py.log"; then
        echo "preflight script printed invalid BAO_ADDR in output" >&2
        exit 1
    fi
done
printf '%s\n' 'preflight profile check: reads BAO_ADDR from env, isolates child env, and fails closed'

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/27\|28\|29\|\[3-9\]\[0-9\]\|\[1-9\]\[0-9\]\[0-9\]/26|28|29|[3-9][0-9]|[1-9][0-9][0-9]/g' "$temporary_root/workflow.yml"
expect_failure macos-26-floor-check "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/workflow_dispatch:/workflow_dispatch:\n  push:/' "$temporary_root/workflow.yml"
expect_failure added-push-trigger "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e "s/github\.actor == 'rknightion'/github.actor == 'someone-else'/" \
    "$temporary_root/workflow.yml"
expect_failure changed-actor "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e "s#refs/heads/main#refs/heads/release#" "$temporary_root/workflow.yml"
expect_failure changed-branch "$temporary_root/workflow.yml" "$packager"

# Keep both dispatch routes exclusive and the preflight job closed to any
# extra action or command that could touch signing material.
for mutation in \
    's/ && !inputs\.production_signing_preflight//' \
    's/ && inputs\.production_signing_preflight//' \
    "s/ && inputs\\.build_variant == 'production'//" \
    's/(production_signing_preflight:\n[^\n]*\n[^\n]*\n +default:) false/$1 true/' \
    's/      - name: Check public identity and profile/      - name: Extra diagnostic step\n        run: true\n      - name: Check public identity and profile/' \
    's/(      - name: Check public identity and profile\n        shell: bash\n)        env:\n          BAO_ADDR: \$\{\{ secrets\.BAO_ADDR \}\}\n/$1/' \
    's/group: protected-package-build/group: separate-package-build/' \
    's/          ulimit -c 0\n//'
do
    perl -0pe "$mutation" "$workflow" > "$temporary_root/workflow.yml"
    expect_failure diagnostic-boundary "$temporary_root/workflow.yml" "$packager"
done

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/contents: read/contents: write/' "$temporary_root/workflow.yml"
expect_failure write-permission "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e \
    's/6db5c3cda055ebb513e7e8233df8672ff34fd1dc/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' \
    "$temporary_root/workflow.yml"
expect_failure changed-protocol-revision "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e \
    's/560cd1b3a2796a99c6873e8e93cc6937fff2c9bb/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/' \
    "$temporary_root/workflow.yml"
expect_failure changed-core-revision "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/(          repository: m7kni\/brewmdm-agent-core\n)/$1          ssh-key: \$\{\{ secrets.BREWMDM_AGENT_CORE_DEPLOY_KEY \}\}\n/' \
    "$temporary_root/workflow.yml"
expect_failure dependency-key-returns "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/(          repository: m7kni\/brewmdm-protocol\n)/$1          ssh-strict: true\n/' \
    "$temporary_root/workflow.yml"
expect_failure dependency-ssh-returns "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/          fetch-depth: 0\n//' "$temporary_root/workflow.yml"
expect_failure shallow-protocol-checkout "$temporary_root/workflow.yml" "$packager"

# The signing material now comes from OpenBao. Putting any of it back into a
# repository secret must fail, whether job-scoped or step-scoped.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e \
    's/^      BREWMDM_SIGNING_IDENTITY: .*$/      BREWMDM_SIGNING_CERTIFICATES_P12_BASE64: \$\{\{ secrets.BREWMDM_SIGNING_CERTIFICATES_P12_BASE64 \}\}/m' \
    "$temporary_root/workflow.yml"
expect_failure job-scoped-signing-secret "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e \
    's/^        run: \|$/        env:\n          BREWMDM_NOTARY_KEY_ID: \$\{\{ secrets.BREWMDM_NOTARY_KEY_ID \}\}\n        run: |/m' \
    "$temporary_root/workflow.yml"
expect_failure reintroduced-repository-secret "$temporary_root/workflow.yml" "$packager"

# A public log prints a variable, an input's default and a literal. Moving the
# private route back into one of them, dropping a mask, or going back to an
# action that prints the route must fail.
for mutation in \
    's/secrets\.BREWMDM_SIGNING_TS_CLIENT_ID/vars.BREWMDM_SIGNING_TS_CLIENT_ID/' \
    's/secrets\.BREWMDM_SIGNING_TS_AUDIENCE/vars.BREWMDM_SIGNING_TS_AUDIENCE/' \
    's/(production-signing-preflight:\n.*?)secrets\.BREWMDM_SIGNING_TS_CLIENT_ID/$1vars.BREWMDM_SIGNING_TS_CLIENT_ID/s' \
    's/secrets\.BAO_ADDR/vars.BAO_ADDR/' \
    's/bao-addr: .*/bao-addr: https:\/\/openbao.example.test/' \
    's/^          bao-addr: .*\n//m' \
    's/^          echo "::add-mask::\$openbao_host"\n//m' \
    's/^          echo "::add-mask::\$\{openbao_host#\*\.\}"\n//m' \
    's{(      - name: Mask the private route\n.*?)(      - name: Join the tailnet as a short-lived node\n.*?)(?=      - name: Drop tailnet)}{$2$1}s' \
    's{(production-signing-preflight:\n.*?)      - name: Mask the private route\n.*?(?=      - name: Join the tailnet)}{$1}s' \
    's/^          echo "::add-mask::\$openbao_ip"\n//m' \
    's/bao-secret\@[0-9a-f]{40}/bao-secret\@06d6727487515cd6628e01696af6f886f1421e04/'
do
    perl -0pe "$mutation" "$workflow" > "$temporary_root/workflow.yml"
    expect_failure private-route-in-public-log "$temporary_root/workflow.yml" "$packager"
done

# The OpenBao roles bind runner_environment=github-hosted and the
# release-signing environment. Drifting back to the self-hosted signing pool,
# to another image, or out of the approval-gated environment must fail the
# gate first, in either job.
for mutation in \
    's/runs-on: xcode-27/runs-on: brewmdm-signing/' \
    's/(production-signing-preflight:\n(?:.*\n)*?    )runs-on: xcode-27/$1runs-on: brewmdm-signing/' \
    's/runs-on: xcode-27/runs-on: macos-26/' \
    's/runs-on: xcode-27/runs-on: [self-hosted, macOS]/' \
    's/^    environment: release-signing\n//m' \
    's/(production-signing-preflight:\n(?:.*\n)*?)    environment: release-signing\n/$1/' \
    's/environment: release-signing/environment: release/'
do
    perl -0pe "$mutation" "$workflow" > "$temporary_root/workflow.yml"
    expect_failure hosted-runner-or-environment "$temporary_root/workflow.yml" "$packager"
done

# The preflight holds the non-cancelling release concurrency group, so it keeps
# its job-wide budget. Losing or widening it must fail.
for mutation in \
    's/(production-signing-preflight:\n(?:.*\n)*?)    timeout-minutes: 15\n/$1/' \
    's/(production-signing-preflight:\n(?:.*\n)*?    timeout-minutes: )15\n/${1}360\n/'
do
    perl -0pe "$mutation" "$workflow" > "$temporary_root/workflow.yml"
    expect_failure preflight-job-timeout "$temporary_root/workflow.yml" "$packager"
done

# The tailnet join, the route drop and the hosts entry are pinned whole and come
# before the reachability probe. A wider tag, a cached tailscale build, accepting
# tailnet DNS, a stored key, keeping the tailnet resolver or losing the join must
# fail. So must repeating the action's own flag, keeping the tailnet's routes, or
# dropping them after the hosts entry, in either job.
for mutation in \
    's/tags: tag:gha/tags: tag:gha,tag:ci-runner/' \
    's/use-cache: false/use-cache: true/' \
    's/ --accept-dns=false//' \
    's/(audience: .*\n)/$1          authkey: \$\{\{ secrets.TS_AUTHKEY \}\}\n/' \
    's/^          sudo networksetup -setdnsservers Ethernet empty\n//m' \
    's/BREWMDM_SIGNING_TS_CLIENT_ID/BREWMDM_DEPLOY_TS_CLIENT_ID/' \
    's/args: --accept-dns=false/args: --accept-routes=false --accept-dns=false/' \
    's/(production-signing-preflight:\n.*?args: )--accept-dns=false/$1--accept-routes=false --accept-dns=false/s' \
    's/^          sudo tailscale set --accept-routes=false --accept-dns=false\n//m' \
    's/(production-signing-preflight:\n.*?)          sudo tailscale set --accept-routes=false --accept-dns=false\n/$1/s' \
    's/^          \[ "\$\(tailscale get accept-routes\)" = false \]\n//m' \
    's{(      - name: Drop tailnet routes and DNS\n.*?)(      - name: Name OpenBao in the hosts file\n.*?)(?=      - name: Preflight OpenBao reachability)}{$2$1}s' \
    's{      - name: Join the tailnet as a short-lived node\n.*?(?=      - name: Name OpenBao in the hosts file)}{}s' \
    's{(      - name: Join the tailnet as a short-lived node\n.*?)(      - name: Preflight OpenBao reachability\n.*?)(?=      - name: Check out repository)}{$2$1}s'
do
    perl -0pe "$mutation" "$workflow" > "$temporary_root/workflow.yml"
    expect_failure tailnet-join-not-pinned "$temporary_root/workflow.yml" "$packager"
done

# The hosted image defaults to an older Xcode than CI and has no SwiftLint.
# Losing either step, drifting to the image default, skipping the checksum or
# selecting Xcode after its first use must fail.
for mutation in \
    's/Xcode_27\.3\.app/Xcode.app/' \
    's/^          echo "DEVELOPER_DIR=.*\n//m' \
    's{      - name: Select the Xcode that CI builds with\n.*?\n\n}{}s' \
    's{(      - name: Select the Xcode that CI builds with\n.*?\n\n)(.*?)(?=      - name: Run complete repository gate)}{$2$1}s' \
    's{      - name: Install checksum-verified SwiftLint\n.*?\n\n}{}s' \
    's/c1e429b0599cf1b516f369a2d9ec04eaf0e436f3c12b637df8851fa52ff694d0/0000000000000000000000000000000000000000000000000000000000000000/' \
    's/("\$swiftlint_archive" \| shasum -a 256 --check)/$1 || true/'
do
    perl -0pe "$mutation" "$workflow" > "$temporary_root/workflow.yml"
    expect_failure hosted-toolchain "$temporary_root/workflow.yml" "$packager"
done

# The signing-slot reachability probe must remain the first step after the
# tailnet join and must not drift to another host or lose its seconds-bounded
# timeout.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/^      - name: Preflight OpenBao reachability$/      - name: Check out repository/m' "$temporary_root/workflow.yml"
expect_failure preflight-not-first "$temporary_root/workflow.yml" "$packager"

# A later compliant block must not satisfy checks for a first step that only
# carries the expected name. Keep this regression because whole-file greps can
# otherwise produce a false pass for the ordering contract.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's{      - name: Preflight OpenBao reachability\n.*?(?=      - name: Check out repository)}{      - name: Preflight OpenBao reachability\n        shell: bash\n        run: |\n          true\n\n$&}ms' "$temporary_root/workflow.yml"
expect_failure first-step-body-not-late-match "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/openbao_host=\$\{BAO_ADDR#https:\/\/\}/openbao_host=other.example/g' "$temporary_root/workflow.yml"
expect_failure preflight-host "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/--max-time 10/--max-time 60/' "$temporary_root/workflow.yml"
expect_failure preflight-timeout "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/runner=\$\{RUNNER_NAME:-unknown\}/runner=unknown/g' "$temporary_root/workflow.yml"
expect_failure preflight-runner-context "$temporary_root/workflow.yml" "$packager"

# Both consumers need their own grant, and the default must stay read-only.
# Moving lines into env can fool permission and ID-token line counts.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/(^  package:\n(?:    [^\n]*\n)*?    permissions:\n      contents: read\n)      id-token: write\n/$1/m' \
    "$temporary_root/workflow.yml"
expect_failure missing-package-id-token "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/(^  production-signing-preflight:\n(?:    [^\n]*\n)*?    permissions:\n      contents: read\n)      id-token: write\n/$1/m' \
    "$temporary_root/workflow.yml"
expect_failure missing-preflight-id-token "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/(^permissions:\n  contents: read\n)/$1  id-token: write\n/m' \
    "$temporary_root/workflow.yml"
expect_failure restored-workflow-id-token "$temporary_root/workflow.yml" "$packager"

perl -0pe '
    s/(^  package:\n(?:    [^\n]*\n)*?)    permissions:\n      contents: read\n      id-token: write\n/$1/m
        or die "missing package permission pin\n";
    s/(^    env:\n)/$1      permissions: fixture-only\n      contents: read\n      id-token: write\n/m
        or die "missing package environment pin\n";
' "$workflow" > "$temporary_root/workflow.yml"
expect_failure package-permissions-in-env "$temporary_root/workflow.yml" "$packager"

# Only an existing package comment gains a CR before its newline. No YAML
# keys, values or commands are added by the mutation.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e '
    s/^(    # A fresh GitHub-hosted Mac for every release, discarded afterwards, so no)(\n)/$1\r$2/m
        or die "canonical workflow comment missing\n";
' "$temporary_root/workflow.yml"
expect_failure noncanonical-workflow-line-ending "$temporary_root/workflow.yml" "$packager"

# An extra action in the package job must fail even when it is itself SHA-pinned.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e \
    's/^      - name: Run complete repository gate$/      - name: Sneak in an extra action\n        uses: actions\/cache\@0000000000000000000000000000000000000000\n\n      - name: Run complete repository gate/m' \
    "$temporary_root/workflow.yml"
expect_failure extra-action "$temporary_root/workflow.yml" "$packager"

# The dependencies are public. A broker step for their old keys must not return.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e \
    's/^      - name: Check out repository$/      - name: Mint deploy-key preflight token\n        run: true\n\n      - name: Check out repository/m' \
    "$temporary_root/workflow.yml"
expect_failure deploy-key-preflight-returns "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/aba9ced2dee8d27fecca3dc7feb1a7f9a52caefa1eb46f3271ea66b6e0e6953f/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' \
    "$temporary_root/workflow.yml"
expect_failure changed-actionlint-checksum "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/^          echo "\$actionlint_directory" >> "\$GITHUB_PATH"\n//m' \
    "$temporary_root/workflow.yml"
expect_failure actionlint-not-on-path "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/--max-time 120/--max-time 0/' "$temporary_root/workflow.yml"
expect_failure unbounded-actionlint-download "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e \
    's#bao-secret\@[0-9a-f]{40}#bao-secret\@main#' \
    "$temporary_root/workflow.yml"
expect_failure mutable-bao-action "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/role: brewmdm-macos-agent/role: brewmdm-website/' "$temporary_root/workflow.yml"
expect_failure changed-bao-role "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/path: brewmdm\/macos-agent/path: brewmdm\/other/' "$temporary_root/workflow.yml"
expect_failure changed-bao-path "$temporary_root/workflow.yml" "$packager"

# The runner is persistent; losing the search-list restore leaves every later
# job on this machine pointing at a deleted keychain.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/^            security list-keychains -d user -s \$\(cat "\$previous_list"\) \|\| true\n//m' \
    "$temporary_root/workflow.yml"
expect_failure missing-keychain-restore "$temporary_root/workflow.yml" "$packager"

# Falling back to PATH openssl reintroduces the LibreSSL failure.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's#"\$openssl_bin" pkcs12#openssl pkcs12#' "$temporary_root/workflow.yml"
expect_failure path-resolved-openssl "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's#^ +openssl_bin=/opt/homebrew/opt/openssl\@3/bin/openssl\n##m' "$temporary_root/workflow.yml"
expect_failure missing-openssl3-resolution "$temporary_root/workflow.yml" "$packager"

# Losing the system root keychains from the search list makes the Apple Root CA
# anchor unreachable, and the pinned identities vanish with no error.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's#^ +/System/Library/Keychains/SystemRootCertificates\.keychain\n##m' "$temporary_root/workflow.yml"
expect_failure missing-system-root-keychain "$temporary_root/workflow.yml" "$packager"

# Dropping the G2 import leaves the pinned identities unable to chain on a machine
# carrying only G1, and find-identity omits them with no error.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's#^ +security import Packaging/apple-developer-id-g2-ca\.pem -k "\$signing_keychain"\n##m' "$temporary_root/workflow.yml"
expect_failure missing-apple-g2-import "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/F16CD3C54C7F83CEA4BF1A3E6A0819C8AAA8E4A1528FD144715F350643D2DF3A/0000000000000000000000000000000000000000000000000000000000000000/' \
    "$temporary_root/workflow.yml"
expect_failure unpinned-apple-g2 "$temporary_root/workflow.yml" "$packager"

# The host check must exist, come before OpenBao is read and be unconditional,
# and the report must never be able to read a secret or stand in for the gate.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's#^ +Scripts/signing-trust\.sh preflight .*\n##m' "$temporary_root/workflow.yml"
expect_failure missing-signing-trust-preflight "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's#(Scripts/signing-trust\.sh preflight \S+)#$1 || true#' "$temporary_root/workflow.yml"
expect_failure tolerated-signing-trust-preflight "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's#^( +Scripts/signing-trust\.sh preflight \S+\n)##m; my $line = $1; s#(          umask 077\n)#$1$line#' \
    "$temporary_root/workflow.yml"
expect_failure late-signing-trust-preflight "$temporary_root/workflow.yml" "$packager"

# The preflight step is one block: nothing may be added to it or around it.
for mutation in \
    's#(      - name: Check the signing host can chain the pinned identities\n)#$1        continue-on-error: true\n#' \
    's#(      - name: Check the signing host can chain the pinned identities\n)#$1        if: always()\n#' \
    's#(      - name: Check the signing host can chain the pinned identities\n)#$1        if: false\n#' \
    's#(          set -euo pipefail\n)(          Scripts/signing-trust\.sh preflight)#$1          exit 0\n$2#' \
    's#(          set -euo pipefail\n)(          Scripts/signing-trust\.sh preflight)#$1          true\n$2#' \
    's#(Check the signing host can chain the pinned identities\n        timeout-minutes: 1\n        shell: bash\n)#$1        env:\n          X: y\n#' \
    's#(Check the signing host can chain the pinned identities\n        timeout-minutes: )1\n#$1 5\n#' \
    's#(Check the signing host can chain the pinned identities\n        timeout-minutes: 1\n)        shell: bash\n#$1        shell: sh\n#'
do
    cp "$workflow" "$temporary_root/workflow.yml"
    perl -0pi -e "$mutation" "$temporary_root/workflow.yml"
    expect_failure signing-trust-preflight-step-not-pinned "$temporary_root/workflow.yml" "$packager"
done

# The report call is pinned whole and sits directly above the first gate.
for mutation in \
    's#(Scripts/signing-trust\.sh report .*\n.*"\$BREWMDM_SIGNING_IDENTITY") \|\| true#$1#' \
    's#(Scripts/signing-trust\.sh report .*\n.*"\$BREWMDM_SIGNING_IDENTITY") \|\| true#$1 || exit 0#' \
    's#("\$BREWMDM_APPLICATION_SIGNING_IDENTITY") ("\$BREWMDM_SIGNING_IDENTITY" \|\| true)#$2#' \
    's#("\$BREWMDM_APPLICATION_SIGNING_IDENTITY") ("\$BREWMDM_SIGNING_IDENTITY" \|\| true)#$1 $1 $2#' \
    's#(          env -i PATH="\$PATH" HOME="\$HOME" RUNNER_TEMP="\$RUNNER_TEMP" \\\n.*\n.*\|\| true\n)(          security find-identity -v -p codesigning "\$signing_keychain"\n)#$2          true\n$1#'
do
    cp "$workflow" "$temporary_root/workflow.yml"
    perl -0pi -e "$mutation" "$temporary_root/workflow.yml"
    expect_failure signing-trust-report-call-not-pinned "$temporary_root/workflow.yml" "$packager"
done

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/env -i PATH="\$PATH" HOME="\$HOME" RUNNER_TEMP="\$RUNNER_TEMP" \\\n +(Scripts)/$1/' \
    "$temporary_root/workflow.yml"
expect_failure signing-trust-report-sees-secrets "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/(security find-identity )-v (-p codesigning "\$signing_keychain" \\\n)/$1$2/' \
    "$temporary_root/workflow.yml"
expect_failure accepts-invalid-identity "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/^          security find-identity -v -p codesigning "\$signing_keychain" \\\n +\| grep "\$BREWMDM_APPLICATION_SIGNING_IDENTITY" >\/dev\/null\n//m' \
    "$temporary_root/workflow.yml"
expect_failure report-replaces-identity-gate "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's#^(          "\$openssl_bin" version \| grep [^\n]+ >/dev/null)$#$1 || true#m' \
    "$temporary_root/workflow.yml"
expect_failure tolerated-openssl-version-check "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/if: always\(\)/if: success()/' "$temporary_root/workflow.yml"
expect_failure conditional-cleanup "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e \
    's/xcrun swift Packaging\/generate-endpoint-update-manifest\.swift/true/' \
    "$temporary_root/workflow.yml"
expect_failure missing-update-manifest-signing "$temporary_root/workflow.yml" "$packager"

# A dispatch must not choose one ring: release creation requires three manifests
# for the same package, and the fixed loop must produce each one.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/for rollout_ring in canary early broad; do/for rollout_ring in canary broad; do/' \
    "$temporary_root/workflow.yml"
expect_failure missing-early-release-manifest "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/endpoint_update_manifest="\$product_package\.\$rollout_ring\.endpoint-update-manifest\.json"/endpoint_update_manifest="\$product_package.endpoint-update-manifest.json"/' \
    "$temporary_root/workflow.yml"
expect_failure non-distinct-release-manifest-paths "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/BREWMDM_ENDPOINT_UPDATE_ROLLOUT_RING="\$rollout_ring"/BREWMDM_ENDPOINT_UPDATE_ROLLOUT_RING=canary/' \
    "$temporary_root/workflow.yml"
expect_failure fixed-release-manifest-ring "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
printf '\n      rollout_ring:\n' >> "$temporary_root/workflow.yml"
expect_failure restored-dispatch-ring "$temporary_root/workflow.yml" "$packager"

# Test builds are supported, but only through the gated build-variant case. An
# unconditional escape hatch must still fail: that is the difference between
# "this build is declared a test build" and "any build may sign with test roots".
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e \
    's/BREWMDM_VERSION="\$BREWMDM_VERSION_INPUT" \\\n/BREWMDM_VERSION="\$BREWMDM_VERSION_INPUT" \\\n            BREWMDM_ENDPOINT_UPDATE_ALLOW_TEST_ONLY=1 \\\n/' \
    "$temporary_root/workflow.yml"
expect_failure test-root-release-signing "$temporary_root/workflow.yml" "$packager"

# A production build must never receive the escape hatch.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/production\) expected_root_eligibility=production; endpoint_update_allow_test_only= ;;/production) expected_root_eligibility=production; endpoint_update_allow_test_only=1 ;;/' \
    "$temporary_root/workflow.yml"
expect_failure production-build-with-test-roots "$temporary_root/workflow.yml" "$packager"

# Dropping the fail-closed arm would let an unknown build variant fall through.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/^            \*\) echo "::error::unknown build_variant=\$BREWMDM_BUILD_VARIANT for release key selection"; exit 1 ;;\n//m' "$temporary_root/workflow.yml"
expect_failure missing-build-variant-consistency-check "$temporary_root/workflow.yml" "$packager"

# The artifact name must carry the build kind so a test-signed package cannot be
# mistaken for a production one after download.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's#name: brewmdm-macos-agent-\$\{\{ inputs\.build_variant \}\}-\$\{\{ github\.sha \}\}#name: brewmdm-macos-agent-unlabelled#' \
    "$temporary_root/workflow.yml"
expect_failure unlabelled-artifact "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's#^ +BREWMDM_BUILD_VARIANT: \$\{\{ inputs\.build_variant \}\}\n##m' "$temporary_root/workflow.yml"
expect_failure missing-build-variant-input "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e \
    's/BREWMDM_ENDPOINT_UPDATE_RELEASE_PRIVATE_KEY_TEST_BASE64/BREWMDM_ENDPOINT_UPDATE_ROLLBACK_PRIVATE_KEY_BASE64/g' \
    "$temporary_root/workflow.yml"
expect_failure automated-rollback-private-key "$temporary_root/workflow.yml" "$packager"

# A production build must not be able to reach the test key. This is the whole
# reason the two live in separate OpenBao paths.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e \
    's/production\) endpoint_update_release_private_key_base64="\$BREWMDM_ENDPOINT_UPDATE_RELEASE_PRIVATE_KEY_PRODUCTION_BASE64"/production) endpoint_update_release_private_key_base64="\$BREWMDM_ENDPOINT_UPDATE_RELEASE_PRIVATE_KEY_TEST_BASE64"/' \
    "$temporary_root/workflow.yml"
expect_failure production-signs-with-test-key "$temporary_root/workflow.yml" "$packager"

# An unknown variant must stop, not fall through to whichever key was last set.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e \
    's/^ +\*\) echo "::error::unknown build_variant=\$BREWMDM_BUILD_VARIANT for release key selection"; exit 1 ;;\n//m' \
    "$temporary_root/workflow.yml"
expect_failure release-key-selection-without-default "$temporary_root/workflow.yml" "$packager"

# The production key must keep its own role and its own path. Pointing either at
# the shared consumer would hand every test build the production signing key.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/^ +role: brewmdm-macos-agent-production\n/          role: brewmdm-macos-agent\n/m' \
    "$temporary_root/workflow.yml"
expect_failure production-key-reuses-shared-role "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/^ +path: brewmdm\/macos-agent-production\n/          path: brewmdm\/macos-agent\n/m' \
    "$temporary_root/workflow.yml"
expect_failure production-key-reuses-shared-path "$temporary_root/workflow.yml" "$packager"

# The test key keeps its own role, path and variant guard in the same way.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/^ +role: brewmdm-macos-agent-update-test\n/          role: brewmdm-macos-agent\n/m' \
    "$temporary_root/workflow.yml"
expect_failure test-key-reuses-shared-role "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/^ +path: brewmdm\/macos-agent-update-test\n/          path: brewmdm\/macos-agent\n/m' \
    "$temporary_root/workflow.yml"
expect_failure test-key-reuses-shared-path "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e "s/^ +if: inputs\\.build_variant == 'test'\n//m" "$temporary_root/workflow.yml"
expect_failure test-key-read-unconditionally "$temporary_root/workflow.yml" "$packager"

# Dropping the variant guard would mint a production-path token on every build.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e "s/^ +if: inputs\\.build_variant == 'production'\n//m" "$temporary_root/workflow.yml"
expect_failure production-key-read-unconditionally "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e \
    's/actions\/upload-artifact\@[0-9a-f]{40}/actions\/upload-artifact\@main/' \
    "$temporary_root/workflow.yml"
expect_failure mutable-action "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/if-no-files-found: error/if-no-files-found: warn/' \
    "$temporary_root/workflow.yml"
expect_failure optional-artifact "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's#\.private-dependencies/protocol-[0-9a-f]+/schema/endpoint-update-limits\.v1\.json#wrong/limits.json#' \
    "$temporary_root/workflow.yml"
expect_failure changed-package-limits-source "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's#\.private-dependencies/protocol-[0-9a-f]+/schema/homebrew-containment-runtime-limits\.v1\.json#wrong/containment-limits.json#' \
    "$temporary_root/workflow.yml"
expect_failure changed-containment-limits-source "$temporary_root/workflow.yml" "$packager"

cp "$packager" "$temporary_root/build-package.sh"
perl -0pi -e 's/--key "\$BREWMDM_NOTARY_KEY"/--keychain-profile legacy/' \
    "$temporary_root/build-package.sh"
expect_failure keychain-profile "$workflow" "$temporary_root/build-package.sh"

cp "$packager" "$temporary_root/build-package.sh"
perl -0pi -e 's/--scripts "\$package_scripts"/--scripts "\$repo_root\/Installer"/' \
    "$temporary_root/build-package.sh"
expect_failure untemplated-installer-scripts "$workflow" "$temporary_root/build-package.sh"

cp "$preinstall" "$temporary_root/preinstall"
perl -0pi -e 's#/usr/sbin/pkgutil --pkg-info#/usr/bin/false --pkg-info#' \
    "$temporary_root/preinstall"
expect_failure disabled-cross-variant-receipt-guard "$workflow" "$packager" "$temporary_root/preinstall"

cp "$preinstall" "$temporary_root/preinstall"
perl -0pi -e 's/27\|28\|29\|\[3-9\]/26|28|29|[3-9]/' \
    "$temporary_root/preinstall"
expect_failure macos-26-installer-floor "$workflow" "$packager" "$temporary_root/preinstall"

cp "$packager" "$temporary_root/build-package.sh"
printf '\nxcrun notarytool store-credentials legacy\n' >> "$temporary_root/build-package.sh"
expect_failure stored-notary-credentials "$workflow" "$temporary_root/build-package.sh"

# Selecting the active root positionally would sign under whichever lineage came
# first in the list, which is precisely what the per-eligibility active list
# exists to prevent.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/sum\(1 for root in roots if root\["eligibility"\] == sys\.argv\[2\]\)/1/' \
    "$temporary_root/workflow.yml"
expect_failure positional-active-root "$temporary_root/workflow.yml" "$packager"

# A count of zero or many must stop the build, not be tolerated.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/^ +test "\$active_root_count" -eq 1\n//m' "$temporary_root/workflow.yml"
expect_failure unchecked-active-root-count "$temporary_root/workflow.yml" "$packager"

# Binding a raw agent-version input straight to the name the signer reads is the
# defect that shipped release b79f3e8a: a plain X.Y.Z floor excludes every
# X.Y.Z-wave.N.<sha> agent, and the endpoint rejects it without a word.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e \
    's/BREWMDM_ENDPOINT_UPDATE_MINIMUM_AGENT_VERSION_INPUT:/BREWMDM_ENDPOINT_UPDATE_MINIMUM_AGENT_VERSION:/' \
    "$temporary_root/workflow.yml"
expect_failure unnormalised-agent-floor "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e \
    's/BREWMDM_ENDPOINT_UPDATE_MAXIMUM_AGENT_VERSION_INPUT:/BREWMDM_ENDPOINT_UPDATE_MAXIMUM_AGENT_VERSION:/' \
    "$temporary_root/workflow.yml"
expect_failure unnormalised-agent-ceiling "$temporary_root/workflow.yml" "$packager"

# Loosening the shape check lets a `waveN` version through, and `wave102` then
# sorts below `wave91` as text.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/\^\[0-9\]\+\\\.\[0-9\]\+\\\.\[0-9\]\+-wave\\\.\[0-9\]\+\\\.\[0-9a-f\]\{7,12\}\$/^[0-9]+\\.[0-9]+\\.[0-9]+([.-][A-Za-z0-9.]+)?\$/' \
    "$temporary_root/workflow.yml"
expect_failure loosened-release-version-shape "$temporary_root/workflow.yml" "$packager"

# Dropping the check, or the read of its result, puts the un-normalised window
# back into the signed bytes.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/^ +Scripts\/normalize-endpoint-update-window\.sh > .*\n//m' \
    "$temporary_root/workflow.yml"
expect_failure dropped-window-normalisation "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/^ +\. "\$RUNNER_TEMP\/endpoint-update-window\.env"\n//m' \
    "$temporary_root/workflow.yml"
expect_failure unsourced-window "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/^ +export BREWMDM_ENDPOINT_UPDATE_MINIMUM_AGENT_VERSION\n//m' \
    "$temporary_root/workflow.yml"
expect_failure unexported-window-floor "$temporary_root/workflow.yml" "$packager"

# Moving the check after the gate means an unmatchable window is only found once
# a real Apple notarisation has already been spent on it.
cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/^ +Scripts\/normalize-endpoint-update-window\.sh > .*\n//m' \
    "$temporary_root/workflow.yml"
perl -0pi -e \
    's/^( +)(\. "\$RUNNER_TEMP\/endpoint-update-window\.env"\n)/$1Scripts\/normalize-endpoint-update-window.sh > "\$RUNNER_TEMP\/endpoint-update-window.env"\n$1$2/m' \
    "$temporary_root/workflow.yml"
expect_failure late-window-normalisation "$temporary_root/workflow.yml" "$packager"

echo 'restricted release workflow policy tests passed'
