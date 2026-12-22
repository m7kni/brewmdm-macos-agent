#!/usr/bin/env bash
set -euo pipefail

# Run only with a freshly minted OpenBao administrative session:
#
#   BAO_ADDR=https://openbao.saga-turtle.ts.net BAO_TOKEN=<short-lived-token> \
#     Scripts/onboard-release-deploy-key-preflight-broker.sh
#
# The token is read from the environment, never printed or written to disk.
# This script creates no GitHub secret or deploy key. It only gives the
# release-package workflow a short-lived GitHub App token that can list deploy
# key metadata on the two private dependency targets.

: "${BAO_ADDR:=https://openbao.saga-turtle.ts.net}"
: "${BAO_TOKEN:?set BAO_TOKEN to a freshly minted OpenBao administrative token}"
export BAO_ADDR

permission_set='brewmdm-macos-agent-release-deploy-key-preflight'
policy="gha-$permission_set"
role="$permission_set"
repository_owner_id='312016889'
installation_id='152180747'
repository_id=$(gh api repos/m7kni/brewmdm-macos-agent --jq .id)

case "$repository_id" in
    ''|*[!0-9]*)
        echo 'could not resolve the numeric macos-agent repository id' >&2
        exit 1
        ;;
esac

temporary_directory=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-deploy-key-preflight.XXXXXX")
trap 'rm -rf -- "$temporary_directory"' EXIT HUP INT TERM
policy_file="$temporary_directory/$policy.hcl"

printf 'path "github-app-broker/token/%s" {\n  capabilities = ["create", "read", "update"]\n}\n' "$permission_set" > "$policy_file"

bao write "github-app-broker/permissionset/$permission_set" \
    installation_id="$installation_id" \
    repositories='brewmdm-protocol,brewmdm-agent-core' \
    permissions=administration=read
bao policy write "$policy" "$policy_file"
bao write "auth/gha/role/$role" - <<EOF
{
  "role_type": "jwt",
  "user_claim": "workflow_ref",
  "bound_audiences": ["https://openbao.saga-turtle.ts.net"],
  "bound_claims_type": "string",
  "bound_claims": {
    "repository_owner_id": "$repository_owner_id",
    "repository_id": "$repository_id",
    "ref": "refs/heads/main",
    "runner_environment": "github-hosted",
    "environment": "release-signing",
    "event_name": "workflow_dispatch"
  },
  "token_policies": ["$policy"],
  "token_ttl": "5m",
  "token_max_ttl": "10m",
  "token_num_uses": 3,
  "token_type": "service"
}
EOF

# Read back only non-secret configuration and refuse to report success unless
# it retains the exact two targets, Administration:read, and the constrained
# OIDC role. A workflow dispatch remains the proof that GitHub's OIDC claims
# and the App installation permission ceiling match this configuration.
permission_set_readback="$temporary_directory/permission-set.json"
role_readback="$temporary_directory/role.json"
bao read -format=json "github-app-broker/permissionset/$permission_set" > "$permission_set_readback"
bao read -format=json "auth/gha/role/$role" > "$role_readback"
expected_policy=$'path "github-app-broker/token/'"$permission_set"$'" {\n  capabilities = ["create", "read", "update"]\n}'
test "$(bao policy read "$policy")" = "$expected_policy"

python3 - "$permission_set_readback" "$role_readback" "$repository_id" <<'PY'
import json
import sys

permission_set = json.load(open(sys.argv[1]))["data"]
role = json.load(open(sys.argv[2]))["data"]
repository_id = sys.argv[3]

assert permission_set["installation_id"] == 152180747
assert set(permission_set["repositories"]) == {"brewmdm-protocol", "brewmdm-agent-core"}
assert permission_set["permissions"] == {"administration": "read"}

assert role["bound_audiences"] == ["https://openbao.saga-turtle.ts.net"]
assert role["bound_claims_type"] == "string"
assert role["role_type"] == "jwt"
assert role["user_claim"] == "workflow_ref"
assert role["bound_claims"] == {
    "repository_owner_id": "312016889",
    "repository_id": repository_id,
    "ref": "refs/heads/main",
    "runner_environment": "github-hosted",
    "environment": "release-signing",
    "event_name": "workflow_dispatch",
}
assert role["token_policies"] == ["gha-brewmdm-macos-agent-release-deploy-key-preflight"]
assert role["token_ttl"] == 300
assert role["token_max_ttl"] == 600
assert role["token_num_uses"] == 3
assert role["token_type"] == "service"
PY

echo "broker preflight onboarding readback passed: permission-set=$permission_set role=$role"
