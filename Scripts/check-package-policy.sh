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

revision='1c1ee4d44d0310f941119ea3204452fd891f4b91'
url='https://github.com/brewmdm/protocol.git'

count=$(grep -Fxc "let protocolRevision = \"$revision\"" "$manifest" || true)
test "$count" -eq 1 || fail "expected exactly one line 'let protocolRevision = \"$revision\"' in $manifest, found $count"

count=$(grep -Fc "url: \"$url\"" "$manifest" || true)
test "$count" -eq 1 || fail "expected exactly one occurrence of 'url: \"$url\"' in $manifest, found $count"

count=$(grep -Fc 'revision: protocolRevision' "$manifest" || true)
test "$count" -eq 1 || fail "expected exactly one occurrence of 'revision: protocolRevision' in $manifest, found $count"

count=$(grep -Fc '.product(name: "BrewMDMProtocol", package: "protocol")' "$manifest" || true)
test "$count" -eq 26 || fail "expected exactly 26 occurrences of '.product(name: \"BrewMDMProtocol\", package: \"protocol\")' in $manifest, found $count"

count=$(grep -Fc '.package(' "$manifest" || true)
test "$count" -eq 1 || fail "expected exactly one '.package(' declaration in $manifest, found $count"

if grep -Eq 'branch:|from:|exact:|\.upToNext|\.range' "$manifest"; then
  fail "found a mutable version selector (branch:/from:/exact:/.upToNext.../.range...) in $manifest; the protocol dependency must be pinned by revision: only"
fi

plutil_value() {
  /usr/bin/plutil -extract "$1" raw -o - "$resolved" 2>/dev/null || fail "plutil could not extract '$1' from $resolved"
}

value=$(plutil_value pins)
test "$value" -eq 1 || fail "expected exactly 1 pin in $resolved, found $value"

value=$(plutil_value pins.0.identity)
test "$value" = 'protocol' || fail "expected pins.0.identity == 'protocol' in $resolved, found '$value'"

value=$(plutil_value pins.0.kind)
test "$value" = 'remoteSourceControl' || fail "expected pins.0.kind == 'remoteSourceControl' in $resolved, found '$value'"

value=$(plutil_value pins.0.location)
test "$value" = "$url" || fail "expected pins.0.location == '$url' in $resolved, found '$value'"

value=$(plutil_value pins.0.state.revision)
test "$value" = "$revision" || fail "expected pins.0.state.revision == '$revision' in $resolved, found '$value'"

value=$(/usr/bin/plutil -extract pins.0.state json -o - "$resolved" 2>/dev/null || true)
expected="{\"revision\":\"$revision\"}"
test "$value" = "$expected" || fail "expected pins.0.state to be exactly $expected in $resolved (no other keys, e.g. a stale branch/version alongside the revision), found '$value'"

echo 'immutable protocol dependency policy passed'
