#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
checker="$repo_root/Scripts/check-build-variant-consistency.sh"
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-build-variant.XXXXXX")
case "$temporary_root" in
  "${TMPDIR:-/tmp}"/brewmdm-build-variant.*) ;;
  *) echo 'unexpected temporary path' >&2; exit 1 ;;
esac
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM

# Every mutation must actually change bytes. A rejection earned by a no-op edit
# proves nothing about the policy, and this repository has been bitten by a
# check that looked strict and asserted nothing.
mutate() {
  name=$1
  shift
  cp "$repo_root/Package.swift" "$temporary_root/Package.swift"
  perl -0pi -e "$1" "$temporary_root/Package.swift"
  if cmp -s "$repo_root/Package.swift" "$temporary_root/Package.swift"; then
    echo "mutation $name changed nothing" >&2
    exit 1
  fi
}

expect_failure() {
  name=$1
  shift
  if "$checker" "$@" >"$temporary_root/$name.stdout" 2>"$temporary_root/$name.stderr"; then
    echo "policy unexpectedly accepted $name" >&2
    exit 1
  fi
  grep -q '^build variant consistency policy failed: ' "$temporary_root/$name.stderr" \
    || { echo "policy failed $name for the wrong reason" >&2; exit 1; }
}

"$checker" "$repo_root/Package.swift" >/dev/null

# The exact defect macos-agent#47 turned out to be: the daemon target compiling
# a #if BREWMDM_BUILD_VARIANT_ branch with no define, so it silently takes the
# #else and verifies against the wrong trust root.
mutate daemon-loses-settings 's/(\n            \],\n            swiftSettings: variantSwiftSettings\n        \),\n        \.executableTarget\(\n            name: "BrewMDMDaemonExecutable")/\n            ]\n        ),\n        .executableTarget(\n            name: "BrewMDMDaemonExecutable"/'
expect_failure daemon-loses-settings "$temporary_root/Package.swift"

mutate endpoint-update-loses-settings 's/name: "BrewMDMEndpointUpdate",\n            dependencies: endpointUpdateDependencies,\n            swiftSettings: variantSwiftSettings/name: "BrewMDMEndpointUpdate",\n            dependencies: endpointUpdateDependencies/'
expect_failure endpoint-update-loses-settings "$temporary_root/Package.swift"

mutate build-target-renamed 's/name: "BrewMDMBuild"/name: "BrewMDMBuildRenamed"/'
expect_failure build-target-renamed "$temporary_root/Package.swift"

expect_failure missing-manifest "$temporary_root/absent-manifest.swift"

# The artifact half needs a built daemon. It is the load-bearing assertion, so
# it is exercised whenever one is present rather than skipped for convenience.
for configuration in release debug; do
  binary="$repo_root/.build/$configuration/brewmdmd"
  test -x "$binary" || continue

  variant=${BREWMDM_BUILD_VARIANT:-production}
  "$checker" "$repo_root/Package.swift" "$binary" "$variant" >/dev/null

  # Asking for the other variant must be refused by the same binary, which is
  # what proves the check reads the artifact rather than the request.
  case "$variant" in
    test) opposite=production ;;
    *) opposite=test ;;
  esac
  expect_failure "artifact-$configuration-$opposite" \
    "$repo_root/Package.swift" "$binary" "$opposite"

  expect_failure "artifact-$configuration-unknown-variant" \
    "$repo_root/Package.swift" "$binary" staging
  break
done

echo 'build variant consistency policy tests passed'
