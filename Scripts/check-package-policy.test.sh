#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
checker="$repo_root/Scripts/check-package-policy.sh"
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-package-policy.XXXXXX")
case "$temporary_root" in
  "${TMPDIR:-/tmp}"/brewmdm-package-policy.*) ;;
  *) echo 'unexpected temporary path' >&2; exit 1 ;;
esac
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM

expect_failure() {
  name=$1
  manifest=$2
  resolved=$3
  if "$checker" "$manifest" "$resolved" >"$temporary_root/$name.stdout" 2>"$temporary_root/$name.stderr"; then
    echo "policy unexpectedly accepted $name" >&2
    exit 1
  fi
  test ! -s "$temporary_root/$name.stdout"
  test "$(cat "$temporary_root/$name.stderr")" = 'immutable protocol dependency policy failed'
}

"$checker" "$repo_root/Package.swift" "$repo_root/Package.resolved"

cp "$repo_root/Package.swift" "$temporary_root/Package.swift"
cp "$repo_root/Package.resolved" "$temporary_root/Package.resolved"

perl -0pi -e 's/d1f8576e2a8a29db65a80678abd26ff7eacf93a2/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' "$temporary_root/Package.swift"
expect_failure changed-manifest-revision "$temporary_root/Package.swift" "$repo_root/Package.resolved"

cp "$repo_root/Package.swift" "$temporary_root/Package.swift"
perl -0pi -e 's#https://github.com/brewmdm/protocol\.git#https://github.com/brewmdm/protocol#' "$temporary_root/Package.swift"
expect_failure changed-url "$temporary_root/Package.swift" "$repo_root/Package.resolved"

cp "$repo_root/Package.swift" "$temporary_root/Package.swift"
perl -0pi -e 's/BrewMDMProtocol/BrewMDMProtocolMutable/' "$temporary_root/Package.swift"
expect_failure changed-product "$temporary_root/Package.swift" "$repo_root/Package.resolved"

cp "$repo_root/Package.swift" "$temporary_root/Package.swift"
perl -0pi -e 's/revision: protocolRevision/branch: "main"/' "$temporary_root/Package.swift"
expect_failure mutable-branch "$temporary_root/Package.swift" "$repo_root/Package.resolved"

cp "$repo_root/Package.swift" "$temporary_root/Package.swift"
perl -0pi -e 's/revision: protocolRevision/exact: "0.1.0"/' "$temporary_root/Package.swift"
expect_failure mutable-exact-version "$temporary_root/Package.swift" "$repo_root/Package.resolved"

cp "$repo_root/Package.swift" "$temporary_root/Package.swift"
perl -0pi -e 's/revision: protocolRevision/from: "0.1.0"/' "$temporary_root/Package.swift"
expect_failure mutable-semantic-range "$temporary_root/Package.swift" "$repo_root/Package.resolved"

cp "$repo_root/Package.resolved" "$temporary_root/Package.resolved"
perl -0pi -e 's/d1f8576e2a8a29db65a80678abd26ff7eacf93a2/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/' "$temporary_root/Package.resolved"
expect_failure changed-resolution "$repo_root/Package.swift" "$temporary_root/Package.resolved"

: >"$temporary_root/Package.resolved"
expect_failure missing-resolution "$repo_root/Package.swift" "$temporary_root/Package.resolved"

echo 'immutable protocol dependency policy tests passed'
