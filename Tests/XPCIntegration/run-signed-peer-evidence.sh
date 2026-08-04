#!/bin/sh
set -eu

if [ "$#" -ne 1 ]; then
    echo "usage: $0 ALLOWED_SIGNING_IDENTITY" >&2
    exit 64
fi

allowed_signing_identity=$1
repo_root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
evidence_dir=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-xpc-evidence.XXXXXX")
launch_domain="gui/$(id -u)"
allowed_service="uk.brewmdm.xpc-evidence.$$.allowed"
wrong_team_service="uk.brewmdm.xpc-evidence.$$.wrong-team"
loaded_allowed=false
loaded_wrong_team=false

cleanup() {
    if [ "$loaded_allowed" = true ]; then
        launchctl bootout "$launch_domain/$allowed_service" >/dev/null 2>&1 || true
    fi
    if [ "$loaded_wrong_team" = true ]; then
        launchctl bootout "$launch_domain/$wrong_team_service" >/dev/null 2>&1 || true
    fi
    rm -rf -- "$evidence_dir"
}
trap cleanup EXIT HUP INT TERM

unsigned_binary="$evidence_dir/unsigned-evidence"
server_binary="$evidence_dir/server"
allowed_client_binary="$evidence_dir/allowed-client"
wrong_identifier_binary="$evidence_dir/wrong-identifier-client"
wrong_signer_binary="$evidence_dir/wrong-signer-client"
allowed_events="$evidence_dir/allowed.events"
wrong_team_events="$evidence_dir/wrong-team.events"
allowed_plist="$evidence_dir/allowed.plist"
wrong_team_plist="$evidence_dir/wrong-team.plist"
server_identifier="uk.brewmdm.xpc-evidence.server"
allowed_client_identifier="uk.brewmdm.xpc-evidence.allowed-client"
deliberately_wrong_team="AAAAAAAAAA"

cd "$repo_root"
xcrun swiftc \
    -parse-as-library \
    -swift-version 6 \
    Sources/BrewMDMXPC/ExecutableSigning.swift \
    Sources/BrewMDMXPC/RootHelperXPC.swift \
    Sources/BrewMDMXPC/RootHelperXPCClient.swift \
    Sources/BrewMDMXPC/RootHelperXPCListener.swift \
    Tests/XPCIntegration/SignedPeerEvidence.swift \
    -o "$unsigned_binary"

cp "$unsigned_binary" "$server_binary"
cp "$unsigned_binary" "$allowed_client_binary"
cp "$unsigned_binary" "$wrong_identifier_binary"
cp "$unsigned_binary" "$wrong_signer_binary"

codesign --force --timestamp=none --sign "$allowed_signing_identity" \
    --identifier "$server_identifier" "$server_binary"
codesign --force --timestamp=none --sign "$allowed_signing_identity" \
    --identifier "$allowed_client_identifier" "$allowed_client_binary"
codesign --force --timestamp=none --sign "$allowed_signing_identity" \
    --identifier uk.brewmdm.xpc-evidence.wrong-client "$wrong_identifier_binary"
codesign --force --timestamp=none --sign - \
    --identifier "$allowed_client_identifier" "$wrong_signer_binary"

allowed_team_identifier=$(codesign -d --verbose=4 "$allowed_client_binary" 2>&1 \
    | awk -F= '/^TeamIdentifier=/{print $2}')
if [ -z "$allowed_team_identifier" ]; then
    echo "the allowed signing identity must supply a Team Identifier" >&2
    exit 1
fi

codesign --verify --strict --verbose=2 "$server_binary"
codesign --verify --strict --verbose=2 "$allowed_client_binary"
codesign --verify --strict --verbose=2 "$wrong_identifier_binary"
codesign --verify --strict --verbose=2 "$wrong_signer_binary"

make_launch_agent() {
    plist_path=$1
    service_name=$2
    expected_team=$3
    event_path=$4
    /usr/libexec/PlistBuddy -c "Clear dict" "$plist_path"
    /usr/libexec/PlistBuddy -c "Add :Label string $service_name" "$plist_path"
    /usr/libexec/PlistBuddy -c "Add :ProgramArguments array" "$plist_path"
    /usr/libexec/PlistBuddy -c "Add :ProgramArguments:0 string $server_binary" "$plist_path"
    /usr/libexec/PlistBuddy -c "Add :ProgramArguments:1 string server" "$plist_path"
    /usr/libexec/PlistBuddy -c "Add :ProgramArguments:2 string $service_name" "$plist_path"
    /usr/libexec/PlistBuddy -c "Add :ProgramArguments:3 string $expected_team" "$plist_path"
    /usr/libexec/PlistBuddy -c "Add :ProgramArguments:4 string $allowed_client_identifier" "$plist_path"
    /usr/libexec/PlistBuddy -c "Add :ProgramArguments:5 string $event_path" "$plist_path"
    /usr/libexec/PlistBuddy -c "Add :MachServices dict" "$plist_path"
    /usr/libexec/PlistBuddy -c "Add :MachServices:$service_name bool true" "$plist_path"
    /usr/libexec/PlistBuddy -c "Add :StandardOutPath string $evidence_dir/server.stdout" "$plist_path"
    /usr/libexec/PlistBuddy -c "Add :StandardErrorPath string $evidence_dir/server.stderr" "$plist_path"
    plutil -lint "$plist_path" >/dev/null
}

make_launch_agent "$allowed_plist" "$allowed_service" "$allowed_team_identifier" "$allowed_events"
launchctl bootstrap "$launch_domain" "$allowed_plist"
loaded_allowed=true

wrong_identifier_output=$("$wrong_identifier_binary" client \
    "$allowed_service" "$allowed_team_identifier" "$server_identifier")
case "$wrong_identifier_output" in
    rejected*) ;;
    *) echo "wrong identifier was not rejected: $wrong_identifier_output" >&2; exit 1 ;;
esac
if ! rg -q "^ready pid=[0-9]+ expected-team=$allowed_team_identifier$" "$allowed_events"; then
    echo "allowed listener did not reach its configured ready state" >&2
    exit 1
fi
if rg -q '^delegate ' "$allowed_events"; then
    echo "wrong identifier reached the listener delegate" >&2
    exit 1
fi

wrong_signer_output=$("$wrong_signer_binary" client \
    "$allowed_service" "$allowed_team_identifier" "$server_identifier")
case "$wrong_signer_output" in
    rejected*) ;;
    *) echo "wrong signer was not rejected: $wrong_signer_output" >&2; exit 1 ;;
esac
if rg -q '^delegate ' "$allowed_events"; then
    echo "wrong signer reached the listener delegate" >&2
    exit 1
fi

allowed_output=$("$allowed_client_binary" client \
    "$allowed_service" "$allowed_team_identifier" "$server_identifier")
allowed_pid=$(printf '%s\n' "$allowed_output" | sed -n 's/^accepted exact-reply pid=//p')
if [ -z "$allowed_pid" ]; then
    echo "allowed client failed: $allowed_output" >&2
    exit 1
fi
if [ "$(rg -c '^delegate ' "$allowed_events")" -ne 1 ]; then
    echo "allowed client did not produce exactly one delegate event" >&2
    exit 1
fi
if ! rg -q "^delegate pid=$allowed_pid euid=$(id -u) egid=$(id -g) asid=[0-9]+$" "$allowed_events"; then
    echo "kernel-populated peer identity did not match the launched client" >&2
    exit 1
fi

launchctl bootout "$launch_domain/$allowed_service"
loaded_allowed=false

make_launch_agent "$wrong_team_plist" "$wrong_team_service" \
    "$deliberately_wrong_team" "$wrong_team_events"
launchctl bootstrap "$launch_domain" "$wrong_team_plist"
loaded_wrong_team=true

wrong_team_output=$("$allowed_client_binary" client \
    "$wrong_team_service" "$allowed_team_identifier" "$server_identifier")
case "$wrong_team_output" in
    rejected*) ;;
    *) echo "wrong team was not rejected: $wrong_team_output" >&2; exit 1 ;;
esac
if ! rg -q "^ready pid=[0-9]+ expected-team=$deliberately_wrong_team$" "$wrong_team_events"; then
    echo "wrong-team listener did not reach its configured ready state" >&2
    exit 1
fi
if rg -q '^delegate ' "$wrong_team_events"; then
    echo "wrong team reached the listener delegate" >&2
    exit 1
fi

launchctl bootout "$launch_domain/$wrong_team_service"
loaded_wrong_team=false

echo "wrong identifier: rejected before delegate ($wrong_identifier_output)"
echo "wrong signer: rejected before delegate ($wrong_signer_output)"
echo "wrong team: rejected before delegate ($wrong_team_output)"
echo "allowed client: $allowed_output"
echo "kernel peer: $(rg '^delegate ' "$allowed_events")"
echo "allowed Team Identifier: $allowed_team_identifier"
echo "signed XPC peer evidence passed"
