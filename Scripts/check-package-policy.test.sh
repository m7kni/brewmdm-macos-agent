#!/bin/sh
set -eu

# Under `set -e`, a bare failing `test`/command exits silently with no
# diagnostic at all -- CI then shows only "Process completed with exit
# code 1" (see Scripts/resolve-protocol-root.sh's header). Name the exact
# command and line that failed before the shell unwinds.
set -o errtrace
trap 'case $- in *e*) echo "check-package-policy.test: FAILED at line $LINENO: $BASH_COMMAND (exit $?)" >&2;; esac' ERR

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
  # The checker now prepends an optional diagnostic line naming which
  # specific assertion failed (Scripts/check-package-policy.sh), so stderr
  # may carry more than one line. Only the final line is the stable,
  # test-checkable marker; require it stay exactly that, whatever
  # diagnostic detail precedes it.
  test "$(tail -n 1 "$temporary_root/$name.stderr")" = 'immutable protocol dependency policy failed'
}

"$checker" "$repo_root/Package.swift" "$repo_root/Package.resolved"

cp "$repo_root/Package.swift" "$temporary_root/Package.swift"
cp "$repo_root/Package.resolved" "$temporary_root/Package.resolved"

perl -0pi -e 's/\.macOS\("27\.0"\)/.macOS("26.0")/' "$temporary_root/Package.swift"
expect_failure macos-26-platform-floor "$temporary_root/Package.swift" "$repo_root/Package.resolved"

cp "$repo_root/Package.swift" "$temporary_root/Package.swift"
perl -0pi -e 's#(url: "[^"\n]+/brewmdm-agent-core\.git",\n[ \t]+revision: ")v[0-9]+\.[0-9]+\.[0-9]+"#${1}v0.1.9"#' "$temporary_root/Package.swift"
expect_failure stale-agent-core-tag "$temporary_root/Package.swift" "$repo_root/Package.resolved"

cp "$repo_root/Package.resolved" "$temporary_root/Package.resolved"
perl -0pi -e 's/a5f4eca9e91084ebe06ec6b1d35222f3e3c4cad2/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' "$temporary_root/Package.resolved"
expect_failure stale-agent-core-revision "$repo_root/Package.swift" "$temporary_root/Package.resolved"

cp "$repo_root/Package.swift" "$temporary_root/Package.swift"
perl -0pi -e 's/747a909139a4a16c75170f43f66e1b7cbf2937f0/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' "$temporary_root/Package.swift"
expect_failure changed-manifest-revision "$temporary_root/Package.swift" "$repo_root/Package.resolved"

cp "$repo_root/Package.swift" "$temporary_root/Package.swift"
perl -0pi -e 's#https://github.com/m7kni/brewmdm-protocol\.git#https://github.com/m7kni/brewmdm-protocol#' "$temporary_root/Package.swift"
expect_failure changed-url "$temporary_root/Package.swift" "$repo_root/Package.resolved"

cp "$repo_root/Package.swift" "$temporary_root/Package.swift"
perl -0pi -e 's#github.com/m7kni/brewmdm-protocol\.git#github.com/brewmdm/protocol.git#' "$temporary_root/Package.swift"
expect_failure redirected-manifest-url "$temporary_root/Package.swift" "$repo_root/Package.resolved"
grep -Fq "expected exactly one occurrence of 'url:" "$temporary_root/redirected-manifest-url.stderr"

cp "$repo_root/Package.resolved" "$temporary_root/Package.resolved"
perl -0pi -e 's#github.com/m7kni/brewmdm-protocol\.git#github.com/brewmdm/protocol.git#' "$temporary_root/Package.resolved"
expect_failure redirected-lockfile-url "$repo_root/Package.swift" "$temporary_root/Package.resolved"
grep -Fq 'expected protocol pin location ==' "$temporary_root/redirected-lockfile-url.stderr"

cp "$repo_root/Package.swift" "$temporary_root/Package.swift"
perl -0pi -e 's/BrewMDMProtocol/BrewMDMProtocolMutable/' "$temporary_root/Package.swift"
expect_failure changed-product "$temporary_root/Package.swift" "$repo_root/Package.resolved"

# The SHA is read out of the manifest rather than written literally: a literal
# would be an occurrence the repin procedure never maintains, and the pin audit
# counts documentation, so it would offset every future count by one forever.
pinned_revision=$(grep -Eo 'let protocolRevision = "[0-9a-f]{40}"' "$repo_root/Package.swift" | grep -Eo '[0-9a-f]{40}')
test -n "$pinned_revision"
cp "$repo_root/Package.swift" "$temporary_root/Package.swift"
perl -0pi -e "s/BREWMDM_PROTOCOL_REVISION_\\\\\\(protocolRevision\\)/BREWMDM_PROTOCOL_REVISION_$pinned_revision/" "$temporary_root/Package.swift"
expect_failure hard-coded-revision-define "$temporary_root/Package.swift" "$repo_root/Package.resolved"

cp "$repo_root/Package.swift" "$temporary_root/Package.swift"
perl -0pi -e 's/BREWMDM_PROTOCOL_REVISION_\\\(protocolRevision\)/BREWMDM_PROTOCOL_REVISION_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' "$temporary_root/Package.swift"
expect_failure drifted-revision-define "$temporary_root/Package.swift" "$repo_root/Package.resolved"

cp "$repo_root/Package.swift" "$temporary_root/Package.swift"
perl -0pi -e 's/^.*BREWMDM_PROTOCOL_REVISION_.*\n//m' "$temporary_root/Package.swift"
expect_failure missing-revision-define "$temporary_root/Package.swift" "$repo_root/Package.resolved"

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
perl -0pi -e 's/747a909139a4a16c75170f43f66e1b7cbf2937f0/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/' "$temporary_root/Package.resolved"
expect_failure changed-resolution "$repo_root/Package.swift" "$temporary_root/Package.resolved"

cp "$repo_root/Package.resolved" "$temporary_root/Package.resolved"
perl -0pi -e 's/"identity" : "swift-asn1"/"identity" : "brewmdm-protocol"/; s#https://github.com/apple/swift-asn1\.git#https://github.com/m7kni/brewmdm-protocol.git#' "$temporary_root/Package.resolved"
expect_failure duplicate-protocol-pin "$repo_root/Package.swift" "$temporary_root/Package.resolved"

: >"$temporary_root/Package.resolved"
expect_failure missing-resolution "$repo_root/Package.swift" "$temporary_root/Package.resolved"

echo 'immutable protocol dependency policy tests passed'
