#!/bin/sh
set -eu

fail() {
  echo 'immutable protocol dependency policy failed' >&2
  exit 1
}

test "$#" -eq 2 || fail
manifest=$1
resolved=$2
test -f "$manifest" || fail
test -f "$resolved" || fail
if ! /usr/bin/plutil -extract pins raw -o - "$resolved" >/dev/null 2>&1; then fail; fi

revision='a69139ccbbb0429eb733a404ef6bb46fab48825c'
url='https://github.com/brewmdm/protocol.git'

test "$(grep -Fxc "let protocolRevision = \"$revision\"" "$manifest")" -eq 1 || fail
test "$(grep -Fc "url: \"$url\"" "$manifest")" -eq 1 || fail
test "$(grep -Fc 'revision: protocolRevision' "$manifest")" -eq 1 || fail
test "$(grep -Fc '.product(name: "BrewMDMProtocol", package: "protocol")' "$manifest")" -eq 18 || fail
test "$(grep -Fc '.package(' "$manifest")" -eq 1 || fail
if grep -Eq 'branch:|from:|exact:|\.upToNext|\.range' "$manifest"; then fail; fi

plutil_value() {
  /usr/bin/plutil -extract "$1" raw -o - "$resolved" 2>/dev/null || fail
}

test "$(plutil_value pins)" -eq 1 || fail
test "$(plutil_value pins.0.identity)" = 'protocol' || fail
test "$(plutil_value pins.0.kind)" = 'remoteSourceControl' || fail
test "$(plutil_value pins.0.location)" = "$url" || fail
test "$(plutil_value pins.0.state.revision)" = "$revision" || fail
test "$(/usr/bin/plutil -extract pins.0.state json -o - "$resolved" 2>/dev/null || true)" = \
  "{\"revision\":\"$revision\"}" || fail

echo 'immutable protocol dependency policy passed'
