#!/bin/sh
set -eu

# `fail` always ends stderr with the exact, stable marker line below --
# Scripts/check-package-policy.test.sh's `expect_failure` helper asserts on
# that literal last line across a dozen deliberately-broken fixtures, so it
# must never change. The optional $1 is an additional diagnostic line
# printed *before* the marker, naming which specific assertion tripped and
# what it expected -- without it, every rejection reads identically as
# "immutable protocol dependency policy failed" with no way to tell which of
# the checks below actually fired, on this machine or any other.
fail() {
  reason=${1:-}
  if [ -n "$reason" ]; then
    echo "check-package-policy: $reason" >&2
  fi
  echo 'immutable protocol dependency policy failed' >&2
  exit 1
}

test "$#" -eq 2 || fail "expected exactly 2 arguments (manifest, resolved), got $#"
manifest=$1
resolved=$2
test -f "$manifest" || fail "manifest not found: $manifest"
test -f "$resolved" || fail "resolved file not found: $resolved"
if ! /usr/bin/plutil -extract pins raw -o - "$resolved" >/dev/null 2>&1; then
  fail "plutil could not extract 'pins' from $resolved -- not a valid plist/JSON or missing that key"
fi

revision='e4440297984b512b4e0edcfd80eab874d36800da'
url='https://github.com/m7kni/brewmdm-protocol.git'
core_revision='2515cc9ec37110a2a376a37e1aed88ee694aff67'
core_tag='v0.1.28'
core_url='https://github.com/m7kni/brewmdm-agent-core.git'

count=$(grep -Fxc '        .macOS("27.0"),' "$manifest" || true)
test "$count" -eq 1 || fail "expected exactly one '.macOS(\"27.0\")' platform floor in $manifest, found $count"

count=$(grep -Fxc "let protocolRevision = \"$revision\"" "$manifest" || true)
test "$count" -eq 1 || fail "expected exactly one line 'let protocolRevision = \"$revision\"' in $manifest, found $count"

count=$(grep -Fc "url: \"$url\"" "$manifest" || true)
test "$count" -eq 1 || fail "expected exactly one occurrence of 'url: \"$url\"' in $manifest, found $count"

count=$(grep -Fc 'revision: protocolRevision' "$manifest" || true)
test "$count" -eq 1 || fail "expected exactly one occurrence of 'revision: protocolRevision' in $manifest, found $count"

count=$(grep -Fc '.define("BREWMDM_PROTOCOL_REVISION_\(protocolRevision)")' "$manifest" || true)
test "$count" -eq 1 || fail "expected exactly one interpolated '.define(\"BREWMDM_PROTOCOL_REVISION_\\(protocolRevision)\")' in $manifest, found $count"

if grep -Eq 'BREWMDM_PROTOCOL_REVISION_[0-9a-f]{40}' "$manifest"; then
  fail "found a hard-coded protocol revision in a BREWMDM_PROTOCOL_REVISION_ define in $manifest; it must interpolate \\(protocolRevision) so a repin cannot silently leave it behind"
fi

count=$(grep -Fo '.product(name: "BrewMDMProtocol", package: "brewmdm-protocol")' "$manifest" | wc -l | tr -d ' ')
test "$count" -eq 23 || fail "expected exactly 23 occurrences of '.product(name: \"BrewMDMProtocol\", package: \"brewmdm-protocol\")' in $manifest, found $count"

count=$(grep -Fc '.package(' "$manifest" || true)
test "$count" -eq 2 || fail "expected exactly two '.package(' declarations in $manifest, found $count"

count=$(grep -Fxc "            url: \"$core_url\"," "$manifest" || true)
test "$count" -eq 1 || fail "expected exactly one agent-core package URL in $manifest, found $count"

count=$(grep -Fxc "            revision: \"$core_tag\"" "$manifest" || true)
test "$count" -eq 1 || fail "expected exactly one agent-core tag $core_tag in $manifest, found $count"

if grep -Eq 'branch:|from:|exact:|\.upToNext|\.range' "$manifest"; then
  fail "found a mutable version selector (branch:/from:/exact:/.upToNext.../.range...) in $manifest; the protocol dependency must be pinned by revision: only"
fi

plutil_value() {
  /usr/bin/plutil -extract "$1" raw -o - "$resolved" 2>/dev/null || fail "plutil could not extract '$1' from $resolved"
}

pin_count=$(plutil_value pins)
protocol_count=0
protocol_index=
core_count=0
core_index=
index=0
while test "$index" -lt "$pin_count"; do
  identity=$(plutil_value "pins.$index.identity")
  if test "$identity" = 'brewmdm-protocol'; then
    protocol_count=$((protocol_count + 1))
    protocol_index=$index
  fi
  if test "$identity" = 'brewmdm-agent-core'; then
    core_count=$((core_count + 1))
    core_index=$index
  fi
  index=$((index + 1))
done
test "$protocol_count" -eq 1 || fail "expected exactly 1 protocol pin in $resolved, found $protocol_count among $pin_count total pins"

value=$(plutil_value "pins.$protocol_index.kind")
test "$value" = 'remoteSourceControl' || fail "expected protocol pin kind == 'remoteSourceControl' in $resolved, found '$value'"

value=$(plutil_value "pins.$protocol_index.location")
test "$value" = "$url" || fail "expected protocol pin location == '$url' in $resolved, found '$value'"

value=$(plutil_value "pins.$protocol_index.state.revision")
test "$value" = "$revision" || fail "expected protocol pin revision == '$revision' in $resolved, found '$value'"

value=$(/usr/bin/plutil -extract "pins.$protocol_index.state" json -o - "$resolved" 2>/dev/null || true)
expected="{\"revision\":\"$revision\"}"
test "$value" = "$expected" || fail "expected protocol pin state to be exactly $expected in $resolved (no other keys, e.g. a stale branch/version alongside the revision), found '$value'"

test "$core_count" -eq 1 || fail "expected exactly 1 agent-core pin in $resolved, found $core_count among $pin_count total pins"

value=$(plutil_value "pins.$core_index.kind")
test "$value" = 'remoteSourceControl' || fail "expected agent-core pin kind == 'remoteSourceControl' in $resolved, found '$value'"

value=$(plutil_value "pins.$core_index.location")
test "$value" = "$core_url" || fail "expected agent-core pin location == '$core_url' in $resolved, found '$value'"

value=$(plutil_value "pins.$core_index.state.branch")
test "$value" = "$core_tag" || fail "expected agent-core pin branch == '$core_tag' in $resolved, found '$value'"

value=$(plutil_value "pins.$core_index.state.revision")
test "$value" = "$core_revision" || fail "expected agent-core pin revision == '$core_revision' in $resolved, found '$value'"

value=$(/usr/bin/plutil -extract "pins.$core_index.state" json -o - "$resolved" 2>/dev/null || true)
expected="{\"revision\":\"$core_revision\",\"branch\":\"$core_tag\"}"
test "$value" = "$expected" || fail "expected agent-core pin state to be exactly $expected in $resolved, found '$value'"

echo 'immutable protocol dependency policy passed'
