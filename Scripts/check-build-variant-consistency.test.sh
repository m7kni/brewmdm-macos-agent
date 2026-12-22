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

mutate variant-marker-loses-settings 's/name: "BrewMDMBuildVariantMarker",\n            cSettings: variantCSettings/name: "BrewMDMBuildVariantMarker"/'
expect_failure variant-marker-loses-settings "$temporary_root/Package.swift"

expect_failure missing-manifest "$temporary_root/absent-manifest.swift"

# The artifact half, against whatever daemon is already built. Its variant is
# deliberately NOT assumed: Packaging/test-package-skeleton.sh rebuilds
# .build/release as `production` on its way past, so after any full gate run the
# binary on disk disagrees with BREWMDM_BUILD_VARIANT. Assuming otherwise made
# this test fail against a correct checker, which is its own small lesson about
# inferring a build's variant from anything but the build.
#
# Exactly one of the two variants must be accepted. That proves the checker
# reads the artifact rather than echoing the request, without a rebuild and
# without caring which variant happens to be sitting there.
for configuration in release debug; do
  binary="$repo_root/.build/$configuration/brewmdmd"
  test -x "$binary" || continue

  accepted=0
  for variant in test production; do
    if "$checker" "$repo_root/Package.swift" "$binary" "$variant" >/dev/null 2>&1; then
      accepted=$((accepted + 1))
    fi
  done
  test "$accepted" -eq 1 || {
    echo "artifact check accepted $accepted of 2 variants for $configuration" >&2
    exit 1
  }

  expect_failure "artifact-$configuration-unknown-variant" \
    "$repo_root/Package.swift" "$binary" staging
  expect_failure "artifact-$configuration-absent-binary" \
    "$repo_root/Package.swift" "$repo_root/.build/$configuration/absent" test
  break
done

echo 'build variant consistency policy tests passed'
