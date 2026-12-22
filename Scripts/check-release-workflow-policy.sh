#!/bin/bash
# bash, not sh: dash has no LINENO, which names the rule that failed.
set -eu

# Every rule passes its own line number, so a refusal says which one it was.
fail() {
    echo "restricted release workflow policy failed: Scripts/check-release-workflow-policy.sh line $1" >&2
    exit 1
}

# Set $expected from a here-document. Never put the here-document inside a
# command substitution: macOS has bash 3.2, which drops a backslash and the
# newline after it there, so continued lines would match on Linux alone.
read_expected() {
    expected=$(cat)
}

test "$#" -eq 3 || fail "$LINENO"
workflow=$1
packager=$2
preinstall=$3
test -f "$workflow" || fail "$LINENO"
test -f "$packager" || fail "$LINENO"
test -f "$preinstall" || fail "$LINENO"

# Require LF line endings before scanning. YAML also treats a carriage return
# as a line break, whereas the record-based checks below split only on LF.
LC_ALL=C /usr/bin/awk 'index($0, "\r") { exit 1 }' "$workflow" || fail "$LINENO"

protocol_revision='7f0642708a1e306bb7ff789448a36340e0367fc6'
core_revision='6fd1ae98332a774abe0b370898ee1ea82a3f1d1c'
checkout_action='actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1'
upload_action='actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9' # v7.0.2
bao_action='rknightion/.github/.github/actions/bao-secret@571c0bfab1c6e088a482cfcaa6d4a36737136b8e' # v1.54.1
broker_action='rknightion/.github/.github/actions/broker-token@571c0bfab1c6e088a482cfcaa6d4a36737136b8e' # v1.54.1
just_action='extractions/setup-just@53165ef7e734c5c07cb06b3c8e7b647c5aa16db3'

trigger_count=$(
    /usr/bin/awk '
        /^on:$/ { in_triggers = 1; next }
        in_triggers && /^[^ ]/ { exit }
        in_triggers && /^  [A-Za-z0-9_-]+:$/ { count += 1 }
        END { print count + 0 }
    ' "$workflow"
)
test "$trigger_count" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '  workflow_dispatch:' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '      - name: Assert macOS 27 floor' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          macos_version=$(/usr/bin/sw_vers -productVersion)' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          macos_major=${macos_version%%.*}' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          case "$macos_major" in' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '            27|28|29|[3-9][0-9]|[1-9][0-9][0-9]) ;;' "$workflow")" -eq 1 || fail "$LINENO"

test "$(grep -Fxc 'macos_version=$(/usr/bin/sw_vers -productVersion)' "$preinstall")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc 'macos_major=${macos_version%%.*}' "$preinstall")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc 'case "$macos_major" in' "$preinstall")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '    27|28|29|[3-9][0-9]|[1-9][0-9][0-9]) ;;' "$preinstall")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc "        /usr/bin/logger -s -t \"__BREWMDM_PRODUCT_IDENTIFIER_PREFIX__.installer\" 'preinstall: BrewMDM requires macOS 27 or later.'" "$preinstall")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '        exit 65' "$preinstall")" -ge 2 || fail "$LINENO"

# Read the maps in scope, not just their counts. Restrict root and direct job
# keys to the literal workflow syntax so aliases or quoted keys cannot define
# another permission map. Step bodies are outside these metadata scopes.
permission_layout=$(/usr/bin/awk '
    /^[^[:space:]#]/ {
        in_jobs = ($0 == "jobs:")
        job = ""
        in_permissions = ($0 == "permissions:")
        if (in_permissions) print
        else if ($0 !~ /^(name: .+|on:|concurrency:|jobs:)$/) exit 1
        next
    }
    in_jobs && /^  [^[:space:]#]/ {
        job = $0
        in_permissions = 0
        next
    }
    in_jobs && /^    [^[:space:]#]/ {
        in_permissions = ($0 == "    permissions:")
        if (in_permissions) { print job; print }
        else if ($0 !~ /^    ((name|if|environment|runs-on|timeout-minutes): .+|(env|steps):)$/) exit 1
        next
    }
    in_permissions && !/^[[:space:]]*(#.*)?$/ { print }
' "$workflow") || fail "$LINENO"
test "$permission_layout" = 'permissions:
  contents: read
  package:
    permissions:
      contents: read
      id-token: write
  production-signing-preflight:
    permissions:
      contents: read
      id-token: write' || fail "$LINENO"

# The two OpenBao consumers need OIDC. No other scopes can grant it, and no
# other write permission is permitted.
test "$(grep -Ec '^[[:space:]]*permissions:' "$workflow")" -eq 3 || fail "$LINENO"
test "$(grep -Fxc '      id-token: write' "$workflow")" -eq 2 || fail "$LINENO"
if grep -E '^[[:space:]]+[A-Za-z0-9_-]+:[[:space:]]+(write|write-all)$' "$workflow" \
    | grep -Fxvq '      id-token: write'; then
    fail "$LINENO"
fi
if grep -Eq '^[[:space:]]*permissions:[[:space:]]*(write-all|read-all)$' "$workflow"; then
    fail "$LINENO"
fi
test "$(grep -Ec '^[[:space:]]*concurrency:' "$workflow")" -eq 1 || fail "$LINENO"
shared_concurrency='concurrency:
  group: protected-package-build
  cancel-in-progress: false'
test "$(grep -FxA 2 'concurrency:' "$workflow")" = "$shared_concurrency" || fail "$LINENO"

job_names=$(/usr/bin/awk '/^jobs:$/ { jobs = 1; next } jobs && /^  [^ #]/ { print }' "$workflow")
test "$job_names" = '  package:
  production-signing-preflight:' || fail "$LINENO"
actor_ref_gate="github.ref == 'refs/heads/main' && github.actor == 'rknightion'"
package_gate=$(/usr/bin/awk '/^  package:$/ { package = 1; next }
    package && /^  [^ #]/ { exit }
    package && /^    if:/ { print }' "$workflow")
test "$package_gate" = "    if: $actor_ref_gate && !inputs.production_signing_preflight" || fail "$LINENO"
preflight_input='      production_signing_preflight:
        description: Check the production signing profile instead of releasing (requires production).
        type: boolean
        default: false'
test "$(grep -FxA 3 '      production_signing_preflight:' "$workflow")" = "$preflight_input" || fail "$LINENO"

# Both jobs start on a fresh GitHub-hosted Mac by masking the private route,
# joining the tailnet as a short-lived node, dropping its routes and naming
# OpenBao in the hosts file. The four steps are pinned whole: the action itself passes --accept-routes, which
# the client refuses twice, so args leave it out and the next step turns it off;
# tag:gha reaches only OpenBao on 443; the client id, the audience and the OpenBao
# address are secrets, because a public log prints a variable and masks a secret;
# the host and the tailnet name are masked before the join, which prints that name
# on macOS, and the address as soon as it is known; nothing is cached between jobs, and the resolver goes back to the runner's own so that
# public names keep resolving. They carry no signing material.
read_expected <<'EOF'
      - name: Mask the private route
        timeout-minutes: 1
        shell: bash
        env:
          BAO_ADDR: ${{ secrets.BAO_ADDR }}
        run: |
          set -euo pipefail
          if ! [[ "$BAO_ADDR" =~ ^https://[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]]; then
            echo '::error::the release-signing secret BAO_ADDR is missing or is not https://host'
            exit 1
          fi
          openbao_host=${BAO_ADDR#https://}
          echo "::add-mask::$openbao_host"
          echo "::add-mask::${openbao_host#*.}"

      - name: Join the tailnet as a short-lived node
        timeout-minutes: 10
        uses: tailscale/github-action@064b10558093f38325e838ddea35486bdc6b1d5c # v4.4.0
        with:
          oauth-client-id: ${{ secrets.BREWMDM_SIGNING_TS_CLIENT_ID }}
          audience: ${{ secrets.BREWMDM_SIGNING_TS_AUDIENCE }}
          tags: tag:gha
          version: '1.104.4'
          args: --accept-dns=false --exit-node=
          use-cache: false

      - name: Drop tailnet routes and DNS
        timeout-minutes: 1
        shell: bash
        run: |
          set -euo pipefail
          sudo tailscale set --accept-routes=false --accept-dns=false
          [ "$(tailscale get accept-routes)" = false ]
          [ "$(tailscale get accept-dns)" = false ]

      - name: Name OpenBao in the hosts file
        timeout-minutes: 1
        shell: bash
        env:
          BAO_ADDR: ${{ secrets.BAO_ADDR }}
        run: |
          set -euo pipefail
          sudo networksetup -setdnsservers Ethernet empty
          sudo networksetup -setsearchdomains Ethernet empty
          openbao_ip=$(tailscale ip -4 openbao)
          test -n "$openbao_ip"
          echo "::add-mask::$openbao_ip"
          printf '%s %s\n' "$openbao_ip" "${BAO_ADDR#https://}" | sudo tee -a /etc/hosts >/dev/null
          sudo dscacheutil -flushcache
          sudo killall -HUP mDNSResponder
EOF
join_expected=$expected
tailscale_action='tailscale/github-action@064b10558093f38325e838ddea35486bdc6b1d5c' # v4.4.0
test "$(grep -Fc "uses: $tailscale_action # v4.4.0" "$workflow")" -eq 2 || fail "$LINENO"
package_join=$(/usr/bin/awk '
    /^  package:$/ { job = 1; next }
    job && /^  [^ #]/ { exit }
    job && /^    steps:$/ { in_steps = 1; next }
    in_steps && $0 == "      - name: Preflight OpenBao reachability" { exit }
    in_steps && !/^ *#/ { print }
' "$workflow")
test "$package_join" = "$join_expected" || fail "$LINENO"
test "$(grep -Fxc '      - name: Mask the private route' "$workflow")" -eq 2 || fail "$LINENO"
test "$(grep -Fxc '      - name: Join the tailnet as a short-lived node' "$workflow")" -eq 2 || fail "$LINENO"
test "$(grep -Fxc '      - name: Drop tailnet routes and DNS' "$workflow")" -eq 2 || fail "$LINENO"
test "$(grep -Fxc '      - name: Name OpenBao in the hosts file' "$workflow")" -eq 2 || fail "$LINENO"

# Pin the whole diagnostic job so it cannot inherit release work, use the
# ordinary secret reader, acquire another record or upload any data.
preflight_job=$(/usr/bin/awk '/^  production-signing-preflight:$/ { job = 1 } job { print }' "$workflow")
read_expected <<EOF
  production-signing-preflight:
    name: Check production signing profile
    if: $actor_ref_gate && inputs.production_signing_preflight && inputs.build_variant == 'production'
    permissions:
      contents: read
      id-token: write
    environment: release-signing
    runs-on: xcode-27
    # This job holds the non-cancelling release concurrency group, so it has a
    # budget for the whole job: the tailnet join (10 minutes), the mask, route
    # drop and hosts entry (1 minute each) step limits, then checkout and the profile check.
    timeout-minutes: 15
    steps:
$join_expected

      - name: Check out repository for profile check
        uses: $checkout_action # v7.0.1
        with:
          persist-credentials: false
      - name: Check public identity and profile
        shell: bash
        run: |
          ulimit -c 0
          exec python3 -I -B -S Packaging/check-production-signing-profile.py 2>/dev/null
EOF
preflight_expected=$expected
test "$preflight_job" = "$preflight_expected" || fail "$LINENO"
test -f "$(dirname -- "$0")/../Packaging/check-production-signing-profile.py" || fail "$LINENO"
test "$(grep -Fxc 'PROFILE_KEY = "BREWMDM_PRODUCTION_DAEMON_PROVISIONING_PROFILE_BASE64"' "$(dirname -- "$0")/../Packaging/check-production-signing-profile.py")" -eq 1 || fail "$LINENO"
# GitHub-hosted, never self-hosted. Until 2026-12-21 this job ran on the
# self-hosted signing pool (label brewmdm-signing), whose machines persist
# between jobs; a label pins a string, not which machines answer it, and once
# handed the signing material to a lab VM that had joined the pool (BMA-0008).
# A public repository must not reach a private or signing runner group at all,
# so both jobs now run on a fresh GitHub-hosted xcode-27 Mac that is discarded
# afterwards. The OpenBao roles bind runner_environment=github-hosted and
# environment=release-signing, which the owner approves on each dispatch.
test "$(grep -Fxc '    runs-on: xcode-27' "$workflow")" -eq 2 || fail "$LINENO"
test "$(grep -Ec '^[[:space:]]*runs-on:' "$workflow")" -eq 2 || fail "$LINENO"
test "$(grep -Fxc '    environment: release-signing' "$workflow")" -eq 2 || fail "$LINENO"
test "$(grep -Ec '^[[:space:]]*environment:' "$workflow")" -eq 2 || fail "$LINENO"

# Reachability must be the first step after the tailnet join, the route drop and
# the hosts entry, before checkout or any repository work. It is deliberately
# credential-free: this probe only proves that the runner can reach the
# fixed OpenBao health endpoint. The name and body are read from the fifth
# step, so a compliant block later in the job cannot satisfy them.
first_step_name=$(
    /usr/bin/awk '
        /^    steps:$/ { in_steps = 1; next }
        in_steps && /^      - name:/ { count += 1; if (count == 5) { print; exit } }
    ' "$workflow"
)
test "$first_step_name" = '      - name: Preflight OpenBao reachability' || fail "$LINENO"
first_step=$(
    /usr/bin/awk '
        /^    steps:$/ { in_steps = 1; next }
        in_steps && /^      - name:/ {
            count += 1
            if (count == 6) exit
        }
        in_steps && count == 5 { print }
    ' "$workflow"
)
# The address is the one secret it may read; it is an identifier, not a credential.
if printf '%s\n' "$first_step" | grep -Fxv '          BAO_ADDR: ${{ secrets.BAO_ADDR }}' \
    | grep -Eq 'BREWMDM_|\$\{\{[[:space:]]*secrets\.'; then
    fail "$LINENO"
fi
first_step_count() {
    printf '%s\n' "$first_step" | grep -Fxc "$1"
}
test "$(grep -Fxc '      - name: Preflight OpenBao reachability' "$workflow")" -eq 1 || fail "$LINENO"
test "$(first_step_count '        timeout-minutes: 1')" -eq 1 || fail "$LINENO"
test "$(first_step_count '          BAO_ADDR: ${{ secrets.BAO_ADDR }}')" -eq 1 || fail "$LINENO"
test "$(first_step_count '          openbao_host=${BAO_ADDR#https://}')" -eq 1 || fail "$LINENO"
test "$(first_step_count '          openbao_url="https://$openbao_host/v1/sys/health"')" -eq 1 || fail "$LINENO"
test "$(first_step_count '          http_status=$(curl \')" -eq 1 || fail "$LINENO"
test "$(first_step_count '            --connect-timeout 5 \')" -eq 1 || fail "$LINENO"
test "$(first_step_count '            --max-time 10 \')" -eq 1 || fail "$LINENO"
test "$(first_step_count '            --retry 0 \')" -eq 1 || fail "$LINENO"
test "$(first_step_count '            --output /dev/null \')" -eq 1 || fail "$LINENO"
test "$(first_step_count "            --write-out '%{http_code}' \\")" -eq 1 || fail "$LINENO"
test "$(first_step_count '            echo "::error::OpenBao reachability preflight failed: cause=unreachable-host runner=${RUNNER_NAME:-unknown} host=$openbao_host curl_exit=$curl_exit"')" -eq 1 || fail "$LINENO"
test "$(first_step_count '              echo "::error::OpenBao reachability preflight failed: cause=unhealthy-response runner=${RUNNER_NAME:-unknown} host=$openbao_host http_status=${http_status:-unknown}"')" -eq 1 || fail "$LINENO"

test "$(grep -Fc "uses: $checkout_action" "$workflow")" -eq 4 || fail "$LINENO"
test "$(grep -Fc "uses: $upload_action" "$workflow")" -eq 1 || fail "$LINENO"
# The deploy-key preflight is the only broker consumer in this release job. Its
# token is constrained to Administration:read on the two private dependency
# targets and is consumed before the first checkout.
test "$(grep -Fc "uses: $broker_action" "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '      - name: Mint deploy-key preflight token' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '        id: deploy-key-preflight-token' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          permission-set: brewmdm-macos-agent-release-deploy-key-preflight' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          GH_TOKEN: ${{ steps.deploy-key-preflight-token.outputs.token }}' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '      - name: Verify private dependency deploy-key registrations' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc "          protocol_keys=\$(gh api --paginate 'repos/m7kni/brewmdm-protocol/keys?per_page=100' \\" "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc "          agent_core_keys=\$(gh api --paginate 'repos/m7kni/brewmdm-agent-core/keys?per_page=100' \\" "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc "            --jq '.[] | select(.read_only == true) | .title')" "$workflow")" -eq 2 || fail "$LINENO"
test "$(grep -Fxc '            brewmdm-brewmdm-macos-agent-ci-2026-08-29 \' "$workflow")" -eq 2 || fail "$LINENO"
test "$(grep -Fxc '            brewmdm-brewmdm-agent-core-ci-2026-08-29 \' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '              echo "::error::deploy-key preflight failed: missing read-only registration target=$target consumer=$consumer"' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -n '      - name: Mint deploy-key preflight token' "$workflow" | head -1 | cut -d: -f1)" \
    -lt "$(grep -n '      - name: Check out repository' "$workflow" | head -1 | cut -d: -f1)" || fail "$LINENO"
test "$(grep -n '      - name: Verify private dependency deploy-key registrations' "$workflow" | head -1 | cut -d: -f1)" \
    -lt "$(grep -n '      - name: Check out repository' "$workflow" | head -1 | cut -d: -f1)" || fail "$LINENO"
# Three uses: the shared Apple material, and each variant's release key from its
# own path. All pinned to the same reviewed action SHA.
test "$(grep -Fc "uses: $bao_action" "$workflow")" -eq 3 || fail "$LINENO"
# Ten pinned actions for packaging. The diagnostic adds one checkout and its
# own tailnet join only.
test "$(grep -Fc "uses: $just_action" "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc "          just-version: '1.60.0'" "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fc 'uses:' "$workflow")" -eq 12 || fail "$LINENO"
test "$(grep -Fxc '      - name: Install checksum-verified actionlint' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc "          actionlint_version='1.7.12'" "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          actionlint_archive="$RUNNER_TEMP/actionlint_${actionlint_version}_darwin_arm64.tar.gz"' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '            --connect-timeout 10 \' "$workflow")" -eq 2 || fail "$LINENO"
test "$(grep -Fxc '            --max-time 120 \' "$workflow")" -eq 2 || fail "$LINENO"
test "$(grep -Fxc "          printf '%s  %s\\n' 'aba9ced2dee8d27fecca3dc7feb1a7f9a52caefa1eb46f3271ea66b6e0e6953f' \\" "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '            "$actionlint_archive" | shasum -a 256 --check' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          echo "$actionlint_directory" >> "$GITHUB_PATH"' "$workflow")" -eq 1 || fail "$LINENO"

# The hosted image defaults to an older Xcode than CI and carries no SwiftLint.
# Both steps are pinned whole, up to the blank line that ends them. Xcode is
# selected before the first swift call, and SwiftLint is there before the gate.
step_text() {
    /usr/bin/awk -v name="      - name: $1" '
        $0 == name { on = 1 }
        on && /^$/ { exit }
        on { print }
    ' "$workflow"
}
step_line() {
    grep -nFx "      - name: $1" "$workflow" | cut -d: -f1
}
read_expected <<'EOF'
      - name: Select the Xcode that CI builds with
        timeout-minutes: 2
        shell: bash
        run: |
          set -euo pipefail
          developer_dir=/Applications/Xcode_27.3.app/Contents/Developer
          if [ ! -d "$developer_dir" ]; then
            echo "::error::the runner image has no $developer_dir"
            ls -d /Applications/Xcode*.app
            exit 1
          fi
          export DEVELOPER_DIR="$developer_dir"
          echo "DEVELOPER_DIR=$DEVELOPER_DIR" >> "$GITHUB_ENV"
          xcodebuild -version
          swift --version
          df -h "$GITHUB_WORKSPACE"
EOF
xcode_expected=$expected
test "$(step_text 'Select the Xcode that CI builds with')" = "$xcode_expected" || fail "$LINENO"
read_expected <<'EOF'
      - name: Install checksum-verified SwiftLint
        timeout-minutes: 3
        shell: bash
        run: |
          set -euo pipefail
          swiftlint_version='0.65.1'
          swiftlint_archive="$RUNNER_TEMP/portable_swiftlint_$swiftlint_version.zip"
          swiftlint_directory="$RUNNER_TEMP/swiftlint"
          curl --fail --location --silent --show-error \
            --connect-timeout 10 \
            --max-time 120 \
            "https://github.com/realm/SwiftLint/releases/download/$swiftlint_version/portable_swiftlint.zip" \
            --output "$swiftlint_archive"
          printf '%s  %s\n' 'c1e429b0599cf1b516f369a2d9ec04eaf0e436f3c12b637df8851fa52ff694d0' \
            "$swiftlint_archive" | shasum -a 256 --check
          mkdir -p "$swiftlint_directory"
          unzip -q "$swiftlint_archive" swiftlint -d "$swiftlint_directory"
          test "$("$swiftlint_directory/swiftlint" version)" = "$swiftlint_version"
          echo "$swiftlint_directory" >> "$GITHUB_PATH"
EOF
swiftlint_expected=$expected
test "$(step_text 'Install checksum-verified SwiftLint')" = "$swiftlint_expected" || fail "$LINENO"
test "$(grep -Fc 'DEVELOPER_DIR=' "$workflow")" -eq 2 || fail "$LINENO"
test "$(step_line 'Select the Xcode that CI builds with')" -lt \
    "$(step_line 'Configure immutable private dependency mirrors')" || fail "$LINENO"
test "$(step_line 'Install checksum-verified SwiftLint')" -lt \
    "$(step_line 'Run complete repository gate')" || fail "$LINENO"
test "$(grep -Fxc '          role: brewmdm-macos-agent' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          path: brewmdm/macos-agent' "$workflow")" -eq 1 || fail "$LINENO"
# All three secret reads and the preflight token stay off their own tailnet
# join path; the job joined once, in its first step.
test "$(grep -Fxc '          join-tailnet: "false"' "$workflow")" -eq 4 || fail "$LINENO"
test "$(grep -Fxc '          persist-credentials: false' "$workflow")" -eq 4 || fail "$LINENO"
test "$(grep -Fxc '          repository: m7kni/brewmdm-protocol' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          repository: m7kni/brewmdm-agent-core' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc "          ref: $protocol_revision" "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc "          ref: $core_revision" "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          fetch-depth: 0' "$workflow")" -eq 2 || fail "$LINENO"
test "$(grep -Fxc "          path: .private-dependencies/protocol-$protocol_revision" "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc "          path: .private-dependencies/agent-core-$core_revision" "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc "            '$protocol_revision'" "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc "            '$core_revision'" "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          ssh-key: ${{ secrets.BREWMDM_PROTOCOL_DEPLOY_KEY }}' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          ssh-key: ${{ secrets.BREWMDM_AGENT_CORE_DEPLOY_KEY }}' "$workflow")" -eq 1 || fail "$LINENO"
protocol_mirror="file://\$GITHUB_WORKSPACE/.private-dependencies/protocol-$protocol_revision"
for origin in 'https://github.com/m7kni/brewmdm-protocol.git' 'https://github.com/brewmdm/protocol.git'; do
  test "$(grep -Fxc "            --original '$origin' \\" "$workflow")" -eq 1 || fail "$LINENO"
  test "$(grep -FxA 1 "            --original '$origin' \\" "$workflow" | grep -Fxc "            --mirror \"$protocol_mirror\"")" -eq 1 || fail "$LINENO"
done
test "$(grep -Fxc "            --original 'https://github.com/m7kni/brewmdm-agent-core.git' \\" "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc "            --mirror \"file://\$GITHUB_WORKSPACE/.private-dependencies/agent-core-$core_revision\"" "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc "          BREWMDM_ENDPOINT_UPDATE_LIMITS=\"\$GITHUB_WORKSPACE/.private-dependencies/protocol-$protocol_revision/schema/endpoint-update-limits.v1.json\" \\" "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc "            BREWMDM_ENDPOINT_UPDATE_LIMITS=\"\$GITHUB_WORKSPACE/.private-dependencies/protocol-$protocol_revision/schema/endpoint-update-limits.v1.json\" \\" "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc "          BREWMDM_CONTAINMENT_RUNTIME_LIMITS=\"\$GITHUB_WORKSPACE/.private-dependencies/protocol-$protocol_revision/schema/homebrew-containment-runtime-limits.v1.json\" \\" "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc "            BREWMDM_ENDPOINT_UPDATE_TRUST_ROOTS=\"\$GITHUB_WORKSPACE/.private-dependencies/protocol-$protocol_revision/schema/endpoint-update-trust-roots.v1.json\" \\" "$workflow")" -eq 1 || fail "$LINENO"

# Two kinds of GitHub secret may appear, and no others. The two scoped read-only
# dependency deploy keys: actions/checkout needs them before any step could fetch
# them, and ci.yml holds the same keys, so duplicating them into OpenBao would put
# one credential in two stores. And three identifiers that are secrets only so
# that a public log masks them: the OpenBao address and the tailnet client id and
# audience. Every signing secret stays in OpenBao and must NOT come back -- a
# reintroduced `${{ secrets.X }}` fails here.
secret_uses=$(grep -Eo '\$\{\{ secrets\.[A-Z0-9_]+ \}\}' "$workflow" | LC_ALL=C sort | uniq -c \
    | /usr/bin/awk '{ print $1, $3 }')
test "$secret_uses" = '9 secrets.BAO_ADDR
1 secrets.BREWMDM_AGENT_CORE_DEPLOY_KEY
1 secrets.BREWMDM_PROTOCOL_DEPLOY_KEY
2 secrets.BREWMDM_SIGNING_TS_AUDIENCE
2 secrets.BREWMDM_SIGNING_TS_CLIENT_ID' || fail "$LINENO"
test "$(grep -Ev '^ *#' "$workflow" | grep -c secrets)" -eq 15 || fail "$LINENO"
# A public log prints a variable, an action input's default and a literal in a
# run block, so none of them may carry the private route.
if grep -Eq '(^|[^A-Za-z0-9_])vars[^A-Za-z0-9_]|\.ts\.net' "$workflow"; then
    fail "$LINENO"
fi
test "$(grep -Fxc '          bao-addr: ${{ secrets.BAO_ADDR }}' "$workflow")" -eq 4 || fail "$LINENO"
for secret in \
    BREWMDM_SIGNING_CERTIFICATES_P12_BASE64 \
    BREWMDM_SIGNING_CERTIFICATES_PASSWORD \
    BREWMDM_NOTARY_KEY_BASE64 \
    BREWMDM_NOTARY_KEY_ID \
    BREWMDM_NOTARY_ISSUER
do
    grep -Fq "secrets.$secret" "$workflow" && fail "$LINENO"
    # Still asserted non-empty at use, now sourced from OpenBao.
    test "$(grep -Fxc "          test -n \"\$$secret\"" "$workflow")" -eq 1 || fail "$LINENO"
done

# Both profile fields share the Apple record. Each variant must use only
# its own field, and each release key still has its own path and role.
for secret in \
    BREWMDM_DAEMON_PROVISIONING_PROFILE_BASE64 \
    BREWMDM_PRODUCTION_DAEMON_PROVISIONING_PROFILE_BASE64 \
    BREWMDM_ENDPOINT_UPDATE_RELEASE_PRIVATE_KEY_TEST_BASE64 \
    BREWMDM_ENDPOINT_UPDATE_RELEASE_PRIVATE_KEY_PRODUCTION_BASE64
do
    grep -Fq "secrets.$secret" "$workflow" && fail "$LINENO"
    test "$(grep -Fc "\$$secret" "$workflow")" -eq 1 || fail "$LINENO"
done
profile_selector=$(sed -n '/^          test -n "$BREWMDM_SIGNING_CERTIFICATES_PASSWORD"$/,/^          test -n "$BREWMDM_NOTARY_KEY_BASE64"$/p' "$workflow")
# macOS sh parses the case terminators in a here-document inside $(...).
# A literal keeps the same exact block without command substitution.
expected_profile_selector='          test -n "$BREWMDM_SIGNING_CERTIFICATES_PASSWORD"
          case "$BREWMDM_BUILD_VARIANT" in
            test) daemon_profile_base64="$BREWMDM_DAEMON_PROVISIONING_PROFILE_BASE64" ;;
            production) daemon_profile_base64="$BREWMDM_PRODUCTION_DAEMON_PROVISIONING_PROFILE_BASE64" ;;
            *) exit 1 ;;
          esac
          test -n "$daemon_profile_base64"
          test -n "$BREWMDM_NOTARY_KEY_BASE64"'
test "$profile_selector" = "$expected_profile_selector" || fail "$LINENO"
test "$(grep -Fc 'daemon_profile_base64' "$workflow")" -eq 4 || fail "$LINENO"
test "$(grep -Fxc '          printf '\''%s'\'' "$daemon_profile_base64" | base64 --decode > "$signing_directory/daemon.provisionprofile"' "$workflow")" -eq 1 || fail "$LINENO"
# The unscoped name must not come back - it is what made a production build
# capable of signing with the test key.
grep -Fq 'BREWMDM_ENDPOINT_UPDATE_RELEASE_PRIVATE_KEY_BASE64' "$workflow" && fail "$LINENO"
if grep -Eq '^      [A-Z0-9_]+:.*\$\{\{ secrets\.' "$workflow"; then
    fail "$LINENO"
fi

# The signing certificate conversion must use an explicitly resolved OpenSSL 3.
# /usr/bin/openssl is LibreSSL and silently lacks -legacy; depending on PATH made
# the step work on one runner and fail on another.
test "$(grep -Fxc '          openssl_bin=/opt/homebrew/opt/openssl@3/bin/openssl' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc "          \"\$openssl_bin\" version | grep '^OpenSSL 3\.' >/dev/null" "$workflow")" -eq 1 || fail "$LINENO"
if grep -Eq '^[[:space:]]+openssl pkcs12' "$workflow"; then
    fail "$LINENO"
fi

# The vendored Apple G2 intermediate must exist, carry the exact expected digest,
# and be imported. Without it the pinned identities cannot chain on a machine that
# has only G1, and find-identity omits them silently.
apple_g2_sha256='F16CD3C54C7F83CEA4BF1A3E6A0819C8AAA8E4A1528FD144715F350643D2DF3A'
apple_g2_pem=$(dirname -- "$packager")/apple-developer-id-g2-ca.pem
test -f "$apple_g2_pem" || fail "$LINENO"
test "$(/usr/bin/openssl x509 -in "$apple_g2_pem" -noout -fingerprint -sha256 | sed 's/.*=//; s/://g')" = "$apple_g2_sha256" || fail "$LINENO"
test "$(grep -Fc "$apple_g2_sha256" "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          security import Packaging/apple-developer-id-g2-ca.pem -k "$signing_keychain"' "$workflow")" -eq 1 || fail "$LINENO"

# The diagnostic must stay a diagnostic. It runs once, with an environment it
# cannot read a secret from, before the assertions, which stay as they are: the
# pinned identity must be VALID for codesigning in all three places.
signing_trust=$(dirname -- "$0")/signing-trust.sh
test -x "$signing_trust" || fail "$LINENO"
test "$(grep -Fc 'Scripts/signing-trust.sh' "$workflow")" -eq 2 || fail "$LINENO"
test "$(grep -Fxc '          env -i PATH="$PATH" HOME="$HOME" RUNNER_TEMP="$RUNNER_TEMP" \' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '            Scripts/signing-trust.sh report Packaging/apple-developer-id-g2-ca.pem "$signing_keychain" \' "$workflow")" -eq 1 || fail "$LINENO"
# The report call is one pinned statement, final argument line and || true
# included, and it sits directly above the FIRST find-identity gate and below the
# G2 import: a report placed after a gate never runs when the gate fails, which is
# the only time it is wanted.
trust_report_line=$(grep -nFx '            Scripts/signing-trust.sh report Packaging/apple-developer-id-g2-ca.pem "$signing_keychain" \' "$workflow" | cut -d: -f1)
trust_report_expected='          env -i PATH="$PATH" HOME="$HOME" RUNNER_TEMP="$RUNNER_TEMP" \
            Scripts/signing-trust.sh report Packaging/apple-developer-id-g2-ca.pem "$signing_keychain" \
            "$BREWMDM_APPLICATION_SIGNING_IDENTITY" "$BREWMDM_SIGNING_IDENTITY" || true'
test "$(sed -n "$((trust_report_line - 1)),$((trust_report_line + 1))p" "$workflow")" = "$trust_report_expected" || fail "$LINENO"
first_find_identity_line=$(grep -nF 'security find-identity' "$workflow" | head -1 | cut -d: -f1)
test "$((trust_report_line + 2))" -eq "$first_find_identity_line" || fail "$LINENO"
test "$trust_report_line" -gt "$(grep -nFx '          security import Packaging/apple-developer-id-g2-ca.pem -k "$signing_keychain"' "$workflow" | cut -d: -f1)" || fail "$LINENO"
test "$(grep -Fxc '          security find-identity -v -p codesigning "$signing_keychain" \' "$workflow")" -eq 3 || fail "$LINENO"
test "$(grep -Fxc '            | grep "$BREWMDM_APPLICATION_SIGNING_IDENTITY" >/dev/null' "$workflow")" -eq 3 || fail "$LINENO"
test "$(grep -Fxc '            | grep "$BREWMDM_SIGNING_IDENTITY" >/dev/null' "$workflow")" -eq 1 || fail "$LINENO"
# A host that cannot chain the pinned identities is refused before it is handed
# them: the preflight comes after the checkout and before the gate and every
# OpenBao read, and nothing makes it optional.
test "$(grep -Fxc '      - name: Check the signing host can chain the pinned identities' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          Scripts/signing-trust.sh preflight Packaging/apple-developer-id-g2-ca.pem' "$workflow")" -eq 1 || fail "$LINENO"
# The step is pinned as ONE contiguous block, name to call, so nothing can be
# added between its lines (an early exit, a tolerated failure) or beside them
# (if:, continue-on-error). A blank line must end it.
trust_step_line=$(grep -nFx '      - name: Check the signing host can chain the pinned identities' "$workflow" | cut -d: -f1)
trust_step_expected='      - name: Check the signing host can chain the pinned identities
        timeout-minutes: 1
        shell: bash
        run: |
          set -euo pipefail
          Scripts/signing-trust.sh preflight Packaging/apple-developer-id-g2-ca.pem'
test "$(sed -n "$trust_step_line,$((trust_step_line + 5))p" "$workflow")" = "$trust_step_expected" || fail "$LINENO"
test -z "$(sed -n "$((trust_step_line + 6))p" "$workflow")" || fail "$LINENO"
if grep -Fq 'continue-on-error' "$workflow"; then
    fail "$LINENO"
fi
trust_preflight_line=$(grep -nFx '          Scripts/signing-trust.sh preflight Packaging/apple-developer-id-g2-ca.pem' "$workflow" | cut -d: -f1)
test "$trust_preflight_line" -gt "$(grep -nFx '      - name: Check out repository' "$workflow" | cut -d: -f1)" || fail "$LINENO"
test "$trust_preflight_line" -lt "$(grep -nFx '        run: just check' "$workflow" | cut -d: -f1)" || fail "$LINENO"
test "$trust_preflight_line" -lt "$(grep -nF 'bao-secret@' "$workflow" | head -1 | cut -d: -f1)" || fail "$LINENO"

# The signing step must re-unlock the keychain both on entry and after the
# release build: either boundary can leave a runner in a fresh
# security session, and a locked keychain reports "no identity found" rather
# than a lock error.
test "$(grep -Fxc '          security unlock-keychain -p '"'"''"'"' "$signing_keychain"' "$workflow")" -eq 3 || fail "$LINENO"

test "$(grep -Fxc '      - name: Run complete repository gate' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '        run: just check' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '      - name: Upload protected package artifacts' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          if-no-files-found: error' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          path: ${{ runner.temp }}/release-artifact/' "$workflow")" -eq 1 || fail "$LINENO"

test "$(grep -Fxc '      - name: Remove signing material' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '        if: always()' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          security delete-keychain "$signing_keychain" >/dev/null 2>&1 || true' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          rm -rf -- "$RUNNER_TEMP/brewmdm-signing"' "$workflow")" -eq 1 || fail "$LINENO"
# A runner account may outlive the job, so the search list must be captured before
# it is replaced and restored on the way out. Without this a later job on the
# same machine inherits a search list naming a deleted keychain.
test "$(grep -Fxc '          security list-keychains -d user | tr -d '"'"'"'"'"' | xargs > "$RUNNER_TEMP/previous-keychain-search-list"' "$workflow")" -eq 1 || fail "$LINENO"
# The search list must carry the system root keychains alongside the signing
# keychain, or trust evaluation cannot reach the Apple Root CA anchor and the
# pinned identities silently disappear from find-identity.
test "$(grep -Fxc '            /System/Library/Keychains/SystemRootCertificates.keychain' "$workflow")" -eq 3 || fail "$LINENO"
test "$(grep -Fxc '            /Library/Keychains/System.keychain \' "$workflow")" -eq 3 || fail "$LINENO"
test "$(grep -Fxc '            security list-keychains -d user -s $(cat "$previous_list") || true' "$workflow")" -eq 1 || fail "$LINENO"

for input in \
    minimum_macos_version \
    maximum_macos_version \
    channel \
    rollback_floor
do
    variable=$(printf '%s' "$input" | tr '[:lower:]' '[:upper:]')
    test "$(grep -Fxc "      BREWMDM_ENDPOINT_UPDATE_$variable: \${{ inputs.$input }}" "$workflow")" -eq 1 || fail "$LINENO"
done

# The two agent-version bounds are the ONLY inputs that reach the signer
# rewritten. Every BrewMDM version is a semver prerelease, so a plain X.Y.Z
# floor excludes the entire fleet and the endpoint rejects the manifest in
# silence -- the defect behind release b79f3e8a.
#
# The raw inputs are bound under _INPUT names and the signer consumes the
# unsuffixed ones, which exist nowhere in the workflow except the file the
# normalisation step writes. That asymmetry is the whole guarantee: a signer
# that never read the file finds them unset and stops. Binding the raw input
# straight to the name the signer reads restores the original defect, so it
# must fail here.
for input in minimum_agent_version maximum_agent_version
do
    variable=$(printf '%s' "$input" | tr '[:lower:]' '[:upper:]')
    test "$(grep -Fxc "      BREWMDM_ENDPOINT_UPDATE_${variable}_INPUT: \${{ inputs.$input }}" "$workflow")" -eq 1 || fail "$LINENO"
    test "$(grep -Fc "BREWMDM_ENDPOINT_UPDATE_$variable:" "$workflow")" -eq 0 || fail "$LINENO"
    test "$(grep -Fc "export BREWMDM_ENDPOINT_UPDATE_$variable" "$workflow")" -eq 1 || fail "$LINENO"
done
test "$(grep -Fxc '      - name: Validate release input and normalise the compatibility window' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          Scripts/normalize-endpoint-update-window.sh > "$RUNNER_TEMP/endpoint-update-window.env"' "$workflow")" -eq 1 || fail "$LINENO"
# The release version has one shape, with the wave a numeric identifier so that
# semver precedence orders releases by wave number.
test "$(grep -Fxc '          [[ "$BREWMDM_VERSION_INPUT" =~ ^[0-9]+\.[0-9]+\.[0-9]+-wave\.[0-9]+\.[0-9a-f]{7,12}$ ]]' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          . "$RUNNER_TEMP/endpoint-update-window.env"' "$workflow")" -eq 1 || fail "$LINENO"
# It must run BEFORE the repository gate, and therefore before the build and the
# Apple notarisation. Discovering an unmatchable window afterwards costs a real
# notarisation and leaves a release that can never be applied.
test "$(grep -n 'Scripts/normalize-endpoint-update-window.sh' "$workflow" | head -1 | cut -d: -f1)" \
    -lt "$(grep -n 'run: just check' "$workflow" | head -1 | cut -d: -f1)" || fail "$LINENO"
normalizer=$(dirname -- "$0")/normalize-endpoint-update-window.sh
test -x "$normalizer" || fail "$LINENO"
if grep -Fq 'rollout_ring:' "$workflow" || grep -Fq 'inputs.rollout_ring' "$workflow"; then
    fail "$LINENO"
fi
# The release key is selected by variant, from two separate OpenBao paths, and
# the selection must stay exhaustive with a failing default. An unknown variant
# reaching the signer is the case this pins shut.
test "$(grep -Fxc '            test) endpoint_update_release_private_key_base64="$BREWMDM_ENDPOINT_UPDATE_RELEASE_PRIVATE_KEY_TEST_BASE64" ;;' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '            production) endpoint_update_release_private_key_base64="$BREWMDM_ENDPOINT_UPDATE_RELEASE_PRIVATE_KEY_PRODUCTION_BASE64" ;;' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '            *) echo "::error::unknown build_variant=$BREWMDM_BUILD_VARIANT for release key selection"; exit 1 ;;' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          test -n "$endpoint_update_release_private_key_base64"' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          printf '\''%s'\'' "$endpoint_update_release_private_key_base64" | base64 --decode > "$signing_directory/endpoint-update-release-key.pem"' "$workflow")" -eq 1 || fail "$LINENO"
# The production key must be read from its own path under its own role, and only
# for a production build. A test build must never mint a token for that path.
test "$(grep -Fxc "        if: inputs.build_variant == 'production'" "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          role: brewmdm-macos-agent-production' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          path: brewmdm/macos-agent-production' "$workflow")" -eq 1 || fail "$LINENO"
# The test key likewise has its own path and role, and is read only for a test build.
test "$(grep -Fxc "        if: inputs.build_variant == 'test'" "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          role: brewmdm-macos-agent-update-test' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          path: brewmdm/macos-agent-update-test' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          for rollout_ring in canary early broad; do' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '            endpoint_update_manifest="$product_package.$rollout_ring.endpoint-update-manifest.json"' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '            BREWMDM_ENDPOINT_UPDATE_RELEASE_PRIVATE_KEY="$signing_directory/endpoint-update-release-key.pem" \' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '            BREWMDM_ENDPOINT_UPDATE_ROLLOUT_RING="$rollout_ring" \' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '              xcrun swift Packaging/generate-endpoint-update-manifest.swift' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '            cp "$endpoint_update_manifest" "$artifact_output/"' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          done' "$workflow")" -eq 1 || fail "$LINENO"

test "$(grep -Fxc '/usr/bin/xcrun notarytool submit "$product_pkg" \' "$packager")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '    --key "$BREWMDM_NOTARY_KEY" \' "$packager")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '    --key-id "$BREWMDM_NOTARY_KEY_ID" \' "$packager")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '    --issuer "$BREWMDM_NOTARY_ISSUER" \' "$packager")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc ': "${BREWMDM_ENDPOINT_UPDATE_LIMITS:?set BREWMDM_ENDPOINT_UPDATE_LIMITS}"' "$packager")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc ': "${BREWMDM_CONTAINMENT_RUNTIME_LIMITS:?set BREWMDM_CONTAINMENT_RUNTIME_LIMITS}"' "$packager")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc ': "${BREWMDM_BUILD_VARIANT:?set BREWMDM_BUILD_VARIANT}"' "$packager")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc 'BREWMDM_ENDPOINT_UPDATE_LIMITS="$BREWMDM_ENDPOINT_UPDATE_LIMITS" \' "$packager")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc 'BREWMDM_CONTAINMENT_RUNTIME_LIMITS="$BREWMDM_CONTAINMENT_RUNTIME_LIMITS" \' "$packager")" -eq 1 || fail "$LINENO"
# Test builds are supported, production builds are supported, and the two can
# never be confused. The test-only escape hatch may appear ONLY as the gated
# variable set by the build-variant case below -- never as a literal
# assignment, and never in the packager. A production build leaves it empty.
test "$(grep -Fxc '            BREWMDM_ENDPOINT_UPDATE_ALLOW_TEST_ONLY="$endpoint_update_allow_test_only" \' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '            test) expected_root_eligibility=test-only; endpoint_update_allow_test_only=1 ;;' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '            production) expected_root_eligibility=production; endpoint_update_allow_test_only= ;;' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '            *) echo "::error::unknown build_variant=$BREWMDM_BUILD_VARIANT for release key selection"; exit 1 ;;' "$workflow")" -eq 1 || fail "$LINENO"
# The active root is selected by variant and exactly one must match. A count of
# zero or many must stop the build; reading the list positionally would sign
# under whichever root happened to be first.
test "$(grep -Fc 'sum(1 for root in roots if root["eligibility"] == sys.argv[2])' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '          test "$active_root_count" -eq 1' "$workflow")" -eq 1 || fail "$LINENO"
grep -Fq '["active"]["eligibility"]' "$workflow" && fail "$LINENO"
test "$(grep -Fxc '      BREWMDM_BUILD_VARIANT: ${{ inputs.build_variant }}' "$workflow")" -eq 1 || fail "$LINENO"
if grep -Eq 'trust_mode|BREWMDM_TRUST_MODE|roots_mode|\["mode"\]' "$workflow"; then
    fail "$LINENO"
fi
# The artifact name carries the build kind, so a test-signed package cannot be
# mistaken for a production one after download.
test "$(grep -Fxc '          name: brewmdm-macos-agent-${{ inputs.build_variant }}-${{ github.sha }}' "$workflow")" -eq 1 || fail "$LINENO"
# Any OTHER appearance of the escape-hatch ENVIRONMENT VARIABLE -- a literal
# =1, an env: entry, a second invocation -- still fails. Only the gated
# assignment above may set it. The lowercase shell variable is separately
# pinned by the two case arms, so it cannot be reassigned unnoticed.
test "$(grep -Fc 'BREWMDM_ENDPOINT_UPDATE_ALLOW_TEST_ONLY' "$workflow")" -eq 1 || fail "$LINENO"
test "$(grep -Fc 'endpoint_update_allow_test_only' "$workflow")" -eq 3 || fail "$LINENO"
test "$(grep -Fc 'BrewMDMAgentBuild.variant.productIdentifierPrefix' "$packager")" -eq 1 || fail "$LINENO"
test "$(grep -Fc 'BrewMDMAgentBuild.variant.installerPackageIdentifier' "$packager")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc 'package_identifier=$compiled_package_identifier' "$packager")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc 'package_version="$BREWMDM_VERSION-$BREWMDM_BUILD_VARIANT"' "$packager")" -eq 1 || fail "$LINENO"
test "$(grep -Fc -- '--scripts "$package_scripts"' "$packager")" -eq 1 || fail "$LINENO"
test "$(grep -Fc 's/__BREWMDM_BUILD_VARIANT__/$BREWMDM_BUILD_VARIANT/g' "$packager")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '    test) other_package_identifier="app.brewmdm.agent.production" ;;' "$preinstall")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc "    production) other_package_identifier=\"uk\"'.brewmdm.agent.test' ;;" "$preinstall")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '/usr/sbin/pkgutil --pkg-info "$other_package_identifier" >/dev/null 2>&1' "$preinstall")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc 'receipt_status=$?' "$preinstall")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc 'case "$receipt_status" in' "$preinstall")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc '    1) ;;' "$preinstall")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc "        /usr/bin/logger -s -t \"\$identifier_prefix.installer\" 'preinstall: refusing cross-variant install while the other BrewMDM package receipt exists; uninstall and re-enrol first.'" "$preinstall")" -eq 1 || fail "$LINENO"
test "$(grep -Fxc "        /usr/bin/logger -s -t \"\$identifier_prefix.installer\" 'preinstall: unable to inspect existing package receipts; refusing install.'" "$preinstall")" -eq 1 || fail "$LINENO"
if grep -Fq -- '--scripts "$repo_root/Installer"' "$packager"; then
    fail "$LINENO"
fi
if grep -Eiq -- 'allow_test_only' "$packager"; then
    fail "$LINENO"
fi
if grep -Eiq -- '--keychain-profile|store-credentials|gh[[:space:]]+release|actions/create-release|rollback.*private|private.*rollback|sign.*rollback|rollback.*sign' "$workflow" "$packager"; then
    fail "$LINENO"
fi

echo 'restricted release workflow policy passed'
