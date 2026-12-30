#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
checker="$repo_root/Scripts/check-ci-policy.sh"
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-ci-policy.XXXXXX")
case "$temporary_root" in
  "${TMPDIR:-/tmp}"/brewmdm-ci-policy.*) ;;
  *) echo 'unexpected temporary path' >&2; exit 1 ;;
esac
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM

expect_failure() {
  name=$1
  workflow=$2
  package_skeleton=${3:-}
  justfile=${4:-}
  if { cmp -s "$repo_root/.github/workflows/ci.yml" "$workflow" || cmp -s "$repo_root/.github/workflows/pr-metadata.yml" "$workflow" || \
      cmp -s "$repo_root/.github/workflows/red-proof.yml" "$workflow" || \
      cmp -s "$repo_root/.github/workflows/workflow-policy.yml" "$workflow"; } && \
      { test -z "$package_skeleton" || cmp -s "$repo_root/Packaging/test-package-skeleton.sh" "$package_skeleton"; } && \
      { test -z "$justfile" || cmp -s "$repo_root/justfile" "$justfile"; }; then
    echo "policy mutation made no change: $name" >&2
    exit 1
  fi
  if test -n "$package_skeleton"; then
    if test -n "$justfile"; then
      if "$checker" "$workflow" "$package_skeleton" "$justfile" >"$temporary_root/$name.stdout" 2>"$temporary_root/$name.stderr"; then
        echo "policy unexpectedly accepted $name" >&2
        exit 1
      fi
    elif "$checker" "$workflow" "$package_skeleton" >"$temporary_root/$name.stdout" 2>"$temporary_root/$name.stderr"; then
      echo "policy unexpectedly accepted $name" >&2
      exit 1
    fi
  elif test -n "$justfile"; then
    if "$checker" "$workflow" "" "$justfile" >"$temporary_root/$name.stdout" 2>"$temporary_root/$name.stderr"; then
      echo "policy unexpectedly accepted $name" >&2
      exit 1
    fi
  else
    if "$checker" "$workflow" >"$temporary_root/$name.stdout" 2>"$temporary_root/$name.stderr"; then
      echo "policy unexpectedly accepted $name" >&2
      exit 1
    fi
  fi
  test ! -s "$temporary_root/$name.stdout"
  test "$(cat "$temporary_root/$name.stderr")" = 'private dependency CI policy failed'
}

# Exercise the default-directory release build command with a Swift stand-in
# that reports the variant it receives, without compiling on the policy runner.
default_package_build=$(sed -n '/^[^$]*\/usr\/bin\/swift build .* -c release$/ {s|/usr/bin/swift|swift|;p;q;}' \
  "$repo_root/Packaging/test-package-skeleton.sh")
test -n "$default_package_build"
variant_probe='swift() { printf "%s\n" "${BREWMDM_BUILD_VARIANT-production}"; }'
for expected_variant in production test; do
  actual_variant=$(
    unset BREWMDM_BUILD_VARIANT
    if [ "$expected_variant" = test ]; then
      export BREWMDM_BUILD_VARIANT=test
    fi
    /bin/sh -eu -c "$variant_probe
$default_package_build"
  )
  if [ "$actual_variant" != "$expected_variant" ]; then
    echo "default packaging build selected $actual_variant, expected $expected_variant" >&2
    exit 1
  fi
done

"$checker" "$repo_root/.github/workflows/ci.yml"
"$checker" "$repo_root/.github/workflows/pr-metadata.yml"

# Plan the real gate and both standalone recipes. The portable CI job does not
# install actionlint; the dry run resolves its path but never runs it.
ln -s /usr/bin/false "$temporary_root/actionlint"
for entry in check policy policy-macos; do
  if ! PATH="$temporary_root:$PATH" just --justfile "$repo_root/justfile" --dry-run --color never "$entry" \
    </dev/null >"$temporary_root/plan" 2>&1; then
    cat "$temporary_root/plan" >&2
    exit 1
  fi
  runs=$(awk '$0 == "Scripts/check-release-workflow-policy.test.sh" { runs++ } END { print runs + 0 }' \
    "$temporary_root/plan")
  if test "$runs" -ne 1; then
    echo "just $entry must schedule the release workflow policy suite once, planned $runs" >&2
    exit 1
  fi
done

# Exercise the container's three builds with a synthetic agent-core checkout.
(
  cd "$temporary_root"
  mkdir -p Scripts Sources/BrewMDMInventoryCore
  source_path=Sources/BrewMDMInventoryCore/SourceJSONPreflight.swift
  echo 'import Foundation' > "$source_path"
  {
    echo "bash -c 'set -euo pipefail"
    sed -n '/^            export LINUX_NEUTRAL_SWIFTPM_SCRATCH=/,/^$/p' "$repo_root/.github/workflows/ci.yml" |
      sed 's|/tmp/|./|g'
  } > exercise.sh
  cat > Scripts/build-linux-neutral.sh <<'BUILD'
#!/bin/sh
set -eu
echo build >> calls
n=$(wc -l < calls | tr -d ' ')
case "$scenario:$n" in
  recover:3|repeat:3|repeat:4|probe:2|mixed:4)
    echo '*** Signal 11: Backtracing from ...'
    echo 'closure #1 in AsyncOperationQueue.signalCompletion(_:) + 292 in swift-package'
    exit 139 ;;
  dispatch*:2|dispatch-repeat:3|mixed:1|near-*:2)
    offset=1130
    manager=_dispatch_mgr_invoke
    process=swift-package
    case "$scenario" in
      dispatch-alt) offset=1120 ;;
      near-offset) offset=1131 ;;
      near-manager) manager=_dispatch_other ;;
      near-process) process=swift-frontend ;;
    esac
    if [ "$scenario" != near-signal ]; then
      echo '*** Signal 11: Backtracing from ...'
    fi
    echo 'Thread 2 "DispatchWorker" crashed:'
    echo
    if [ "$scenario" = near-thread ]; then
      echo '0  0xabc other_function + 12 in libdispatch.so'
      echo 'Thread 3 "DispatchWorker":'
    fi
    echo "0  0xabc _dispatch_event_loop_drain + $offset in libdispatch.so"
    echo "1  0xdef $manager + 42 in libdispatch.so"
    echo 'Thread 4:'
    if [ "$scenario" != near-planning ]; then
      echo "0  0xabc TaskPlanning + 12 in $process at swift-build/Sources/SWBCore/TaskPlanning.swift:10:1"
    fi
    echo '1  0xdef other_function + 12 in swift-package'
    if [ "$scenario" = near-status ]; then exit 1; fi
    exit 139 ;;
  other:3) exit 139 ;;
  compile:1) exit 1 ;;
  unrelated:2) echo 'error: missing dependency'; exit 1 ;;
  accepted:2) exit 0 ;;
esac
if grep -q '^import Darwin$' Sources/BrewMDMInventoryCore/SourceJSONPreflight.swift; then
  echo "SourceJSONPreflight.swift:267:8: error: no such module 'Darwin'" >&2
  exit 1
fi
BUILD
  chmod +x Scripts/build-linux-neutral.sh
  check_build() {
    : > calls
    result=0
    scenario=$1 bash exercise.sh >output 2>&1 || result=$?
    if [ "$result" != "$2" ] || [ "$(wc -l < calls)" -ne "$3" ] ||
       [ "$(grep -c 'Retrying' output || true)" -ne "$4" ] ||
       [ "$(cat "$source_path")" != 'import Foundation' ]; then
      cat output >&2
      echo "unexpected Linux-neutral result for $1: $result, $(wc -l < calls) builds" >&2
      exit 1
    fi
  }
  check_build normal 0 3 0
  check_build recover 0 4 1
  check_build probe 0 4 1
  check_build repeat 139 4 1
  check_build dispatch 0 4 1
  check_build dispatch-alt 0 4 1
  check_build dispatch-repeat 139 3 1
  # A crash in the restored build cannot spend a second retry on a different trace.
  check_build mixed 139 4 1
  for mismatch in offset manager process signal thread planning; do
    check_build "near-$mismatch" 139 2 0
  done
  check_build near-status 1 2 0
  check_build other 139 3 0
  check_build compile 1 1 0
  check_build unrelated 1 2 0
  check_build accepted 1 2 0
)

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/27\|28\|29\|\[3-9\]\[0-9\]\|\[1-9\]\[0-9\]\[0-9\]/26|28|29|[3-9][0-9]|[1-9][0-9][0-9]/g' "$temporary_root/ci.yml"
expect_failure macos-26-floor-check "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/runs-on: xcode-27/runs-on: macos-26-intel/' "$temporary_root/ci.yml"
expect_failure non-arm64-runner "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^  linux-neutral:\n.*?(?=^  installer:)//ms' "$temporary_root/ci.yml"
expect_failure missing-linux-neutral-job "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/(library\/swift:6\.4\@sha256:)[0-9a-f]{64}/${1}aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' "$temporary_root/ci.yml"
expect_failure changed-linux-neutral-swift-image-digest "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/b9b5e71852eac5a5b0fa29e8ea2bd36944585dd0/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' "$temporary_root/ci.yml"
expect_failure changed-protocol-revision "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/8ad2f670ca7a2d522160bb05b4df5bf8fde5ea0c/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' "$temporary_root/ci.yml"
expect_failure changed-agent-core-revision "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/          fetch-depth: 0\n//' "$temporary_root/ci.yml"
expect_failure shallow-protocol-checkout "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/variant: \[production, test\]/variant: [production]/' "$temporary_root/ci.yml"
expect_failure dropped-test-build-variant "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/ --disable-dependency-cache//g' "$temporary_root/ci.yml"
expect_failure shared-swiftpm-dependency-cache "$temporary_root/ci.yml"

for mutation in \
  'cache-build-products:s{\.build/repositories/swift-asn1-\*}{.build}' \
  'cache-test-products:s#(  swift-test:.*?)(\.build/repositories/swift-crypto-\*)#$1.build#s' \
  'cache-all-mirrors:s{\.build/repositories/swift-crypto-\*}{.build/repositories}' \
  'serial-missing-protocol:s/^          BREWMDM_PROTOCOL_ROOT: .*\n//m' \
  'serial-other-scratch:s/^          SWIFTPM_SCRATCH_PATH: .*$/          SWIFTPM_SCRATCH_PATH: other/m' \
  'serial-conditional:s/Run Swift tests\n/Run Swift tests\n        if: false\n/' \
  'cache-ignores-lock:s/Package\.swift Package\.resolved/Package.swift/' \
  'cache-ignores-xcode:s/xcodebuild -version && //' \
  'cache-prefix:s/          key: swiftpm/          restore-keys: swiftpm\n          key: swiftpm/'; do
  cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
  perl -0pi -e "${mutation#*:}" "$temporary_root/ci.yml"
  expect_failure "${mutation%%:*}" "$temporary_root/ci.yml"
done

# The dependencies are public: no job may hold a key or a secret for them again.
cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/(          repository: m7kni\/brewmdm-protocol\n)/$1          ssh-key: \x24\x7b\x7b secrets.BREWMDM_PROTOCOL_DEPLOY_KEY \x7d\x7d\n/' "$temporary_root/ci.yml"
expect_failure deploy-key-returns "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/(          repository: m7kni\/brewmdm-agent-core\n)/$1          ssh-strict: true\n/' "$temporary_root/ci.yml"
expect_failure ssh-checkout-returns "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's#file://\$GITHUB_WORKSPACE/.private-dependencies/protocol-[0-9a-f]+#file:///tmp/protocol#' "$temporary_root/ci.yml"
expect_failure changed-mirror "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/permissions:\n  contents: read/permissions: write-all/' "$temporary_root/ci.yml"
expect_failure write-all-permissions "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/jobs:\n/jobs:\n  permissions: { contents: write }\n/' "$temporary_root/ci.yml"
expect_failure job-permission-escalation "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/pull_request:/pull_request_target:/' "$temporary_root/ci.yml"
expect_failure privileged-pull-request-trigger "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/workflow_dispatch:/workflow_dispatch:\n  workflow_run:/' "$temporary_root/ci.yml"
expect_failure privileged-workflow-run-trigger "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^permissions:/env:\n  FIXTURE: \x24\x7b\x7b secrets[\x27FIXTURE_SECRET\x27] \x7d\x7d\n\npermissions:/m' "$temporary_root/ci.yml"
expect_failure bracketed-secret "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/persist-credentials: false/persist-credentials: false\n          token: \x24\x7b\x7b secrets.SECOND_SECRET \x7d\x7d/' "$temporary_root/ci.yml"
expect_failure second-secret "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/persist-credentials: false/persist-credentials: true/' "$temporary_root/ci.yml"
expect_failure persisted-credentials "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/(  policy:\n(?:.*\n)*?          just-version: )\x271\.60\.0\x27/$1\x27latest\x27/' "$temporary_root/ci.yml"
expect_failure unpinned-linux-just "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/(ACTIONLINT_SHA256: ")[0-9a-f]{64}/${1}aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' "$temporary_root/ci.yml"
expect_failure changed-actionlint-digest "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/ \| sha256sum --check --strict//' "$temporary_root/ci.yml"
expect_failure unchecked-actionlint "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/(printf \x27%s  %s\\n\x27 \x27)[0-9a-f]{64}/${1}aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' "$temporary_root/ci.yml"
expect_failure changed-swiftlint-digest "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/(      # The hosted image has no SwiftLint.*?\n\n)(      - name: Enforce SwiftLint baseline\n.*?\n\n)/$2$1/s' "$temporary_root/ci.yml"
expect_failure swiftlint-installed-after-use "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/ACTIONLINT_VERSION: "1\.7\.12"/ACTIONLINT_VERSION: "0.0.0"/' "$temporary_root/ci.yml"
expect_failure changed-actionlint-version "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's#(  actionlint:\n)#$1      - name: Reinstall task tools\n        run: go install example.invalid/actionlint\n#' "$temporary_root/ci.yml"
expect_failure duplicate-runner-tool-install "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's#^        run: just lint-workflows$#        run: true#m' "$temporary_root/ci.yml"
expect_failure skipped-actionlint "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's#\$GITHUB_WORKSPACE/\.build#\$HOME/.brewmdm-swiftpm#' "$temporary_root/ci.yml"
expect_failure persistent-swiftpm-scratch "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/--scratch-path "\$SWIFTPM_SCRATCH_PATH" //' "$temporary_root/ci.yml"
expect_failure missing-swiftpm-scratch-path "$temporary_root/ci.yml"

cp "$repo_root/justfile" "$temporary_root/justfile"
perl -0pi -e 's/--no-parallel/--parallel/g' "$temporary_root/justfile"
expect_failure parallel-swift-suite "$repo_root/.github/workflows/ci.yml" "" "$temporary_root/justfile"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/(uses: actions\/checkout@[^\n]+)/$1\n      - uses: actions\/setup-node@main/' "$temporary_root/ci.yml"
expect_failure unpinned-extra-action "$temporary_root/ci.yml"

cp "$repo_root/justfile" "$temporary_root/justfile"
perl -0pi -e 's/^    Scripts\/check-package-policy\.test\.sh\n//m' "$temporary_root/justfile"
expect_failure missing-package-policy-check "$repo_root/.github/workflows/ci.yml" "" "$temporary_root/justfile"

cp "$repo_root/justfile" "$temporary_root/justfile"
perl -0pi -e 's/^    Packaging\/test-package-skeleton\.sh\n//m; s/\z/\n# decoy recipe must not satisfy packaging-check\ndecoy-packaging:\n    Packaging\/test-package-skeleton.sh\n/' "$temporary_root/justfile"
expect_failure misplaced-package-skeleton "$repo_root/.github/workflows/ci.yml" "" "$temporary_root/justfile"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/(  packaging:\n(?:.*\n){0,4}?    timeout-minutes:) 30/$1 5/' "$temporary_root/ci.yml"
expect_failure shortened-packaging-timeout "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/(  swift-test:\n(?:.*\n){0,4}?    timeout-minutes:) 30/$1 20/' "$temporary_root/ci.yml"
expect_failure shortened-swift-test-timeout "$temporary_root/ci.yml"

cp "$repo_root/justfile" "$temporary_root/justfile"
perl -0pi -e 's/^    Packaging\/test-package-skeleton\.sh$/    BREWMDM_AGENT_CORE_ROOT="\/tmp\/agent-core" Packaging\/test-package-skeleton.sh/m' "$temporary_root/justfile"
expect_failure ci-only-agent-core-root "$repo_root/.github/workflows/ci.yml" "" "$temporary_root/justfile"

cp "$repo_root/justfile" "$temporary_root/justfile"
perl -0pi -e 's/^    Packaging\/test-package-skeleton\.sh$/    BREWMDM_PROTOCOL_ROOT="\/tmp\/protocol" Packaging\/test-package-skeleton.sh/m' "$temporary_root/justfile"
expect_failure ci-only-protocol-root "$repo_root/.github/workflows/ci.yml" "" "$temporary_root/justfile"

# Every script line of a recipe the gate relies on is pinned: dropping any one of them from its
# recipe must fail the checker. The lines are read from the real justfile, so a line added to one of
# these recipes without a pin fails here too.
drop_recipe_line() {
  awk -v recipe="$1" -v drop="$2" '
    index($0, recipe ":") == 1 { in_recipe = 1; print; next }
    in_recipe && /^[a-z][a-z0-9_-]*([^:]*)?:/ { in_recipe = 0 }
    in_recipe && !dropped && $0 == drop { dropped = 1; next }
    { print }
  ' "$repo_root/justfile" > "$temporary_root/justfile"
}

for recipe in policy policy-macos policy-release installer-check uninstall-check packaging-check; do
  awk -v recipe="$recipe" '
    index($0, recipe ":") == 1 { in_recipe = 1; next }
    in_recipe && /^[a-z][a-z0-9_-]*([^:]*)?:/ { in_recipe = 0 }
    in_recipe && /^    / { print }
  ' "$repo_root/justfile" > "$temporary_root/$recipe.lines"
  test -s "$temporary_root/$recipe.lines"
  index=0
  while IFS= read -r line; do
    index=$((index + 1))
    drop_recipe_line "$recipe" "$line"
    expect_failure "dropped-$recipe-line-$index" "$repo_root/.github/workflows/ci.yml" "" "$temporary_root/justfile"
  done < "$temporary_root/$recipe.lines"
done

for line in '    just --fmt --check' '        git diff --check "origin/$GITHUB_BASE_REF...HEAD"'; do
  index=$((${index:-0} + 1))
  drop_recipe_line fmt-check "$line"
  expect_failure "dropped-fmt-check-line-$index" "$repo_root/.github/workflows/ci.yml" "" "$temporary_root/justfile"
done

# Both standalone recipes must keep the shared release policy dependency.
for recipe in policy policy-macos; do
  awk -v recipe="$recipe" '$0 == recipe ": policy-release" { $0 = recipe ":" } { print }' \
    "$repo_root/justfile" > "$temporary_root/justfile"
  expect_failure "dropped-$recipe-release-dependency" "$repo_root/.github/workflows/ci.yml" "" "$temporary_root/justfile"
done

# The gate recipe and the variant recipe CI mirrors cannot lose a leg or a dependency.
cp "$repo_root/justfile" "$temporary_root/justfile"
perl -0pi -e 's/ test build variant-check packaging-check/ test build packaging-check/' "$temporary_root/justfile"
expect_failure gate-drops-variant-check "$repo_root/.github/workflows/ci.yml" "" "$temporary_root/justfile"

cp "$repo_root/justfile" "$temporary_root/justfile"
perl -0pi -e 's/(variant-check variant=env\([^\n]*\)): build/$1:/' "$temporary_root/justfile"
expect_failure variant-check-without-build "$repo_root/.github/workflows/ci.yml" "" "$temporary_root/justfile"

# The packaging gate checks the compiled branch of the daemon it builds for each variant.
for mutation in \
  'dropped-production-variant-check:s/^[^\n]*"\$release_artifacts\/brewmdmd" production\n//m' \
  'dropped-test-variant-check:s/^[^\n]*"\$test_release_artifacts\/brewmdmd" test\n//m' \
  'test-variant-check-reads-production:s/"\$test_release_artifacts\/brewmdmd" test$/"\$release_artifacts\/brewmdmd" test/m'; do
  cp "$repo_root/Packaging/test-package-skeleton.sh" "$temporary_root/test-package-skeleton.sh"
  perl -0pi -e "${mutation#*:}" "$temporary_root/test-package-skeleton.sh"
  expect_failure "${mutation%%:*}" "$repo_root/.github/workflows/ci.yml" "$temporary_root/test-package-skeleton.sh"
done

# The default build inherits the variant; the opposite variant uses the scratch directory.
# The scratch build takes its dependencies from the default build, not the network.
for mutation in \
  'default-build-forces-production:s{^/usr/bin/swift build}{BREWMDM_BUILD_VARIANT=production /usr/bin/swift build}m' \
  'default-bin-path-forces-production:s{^default_artifacts=\$\(/usr/bin/swift}{default_artifacts=\$(BREWMDM_BUILD_VARIANT=production /usr/bin/swift}m' \
  'scratch-build-repeats-test:s/test\) scratch_variant=production/test) scratch_variant=test/' \
  'scratch-build-uses-default-directory:s/ --scratch-path "\$scratch_build_root" --skip-update/ --skip-update/g' \
  'scratch-build-clones-dependencies-again:s/^\/bin\/cp -R "\$repo_root\/\.build\/repositories".*\n//m' \
  'scratch-build-updates-dependencies:s/ --skip-update//g'; do
  cp "$repo_root/Packaging/test-package-skeleton.sh" "$temporary_root/test-package-skeleton.sh"
  perl -0pi -e "${mutation#*:}" "$temporary_root/test-package-skeleton.sh"
  expect_failure "${mutation%%:*}" "$repo_root/.github/workflows/ci.yml" "$temporary_root/test-package-skeleton.sh"
done

# ci-success must keep failing on a core job that was skipped or never ran.
cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/      - name: Fail if a core job did not succeed\n.*?(?=      - name: All required jobs passed)//s' "$temporary_root/ci.yml"
expect_failure missing-core-job-step "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/ "\$SWIFT_TEST"; do/; do/' "$temporary_root/ci.yml"
expect_failure core-job-step-ignores-swift-test "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/              success:\*\|skipped:true\) ;;/              success:*|skipped:*) ;;/' "$temporary_root/ci.yml"
expect_failure core-job-step-accepts-skipped "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/          PACKAGING: \$\{\{ needs.packaging.result \}\}\n//' "$temporary_root/ci.yml"
expect_failure core-job-step-drops-packaging-result "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/github\.event_name == \x27pull_request\x27 && needs\.policy\.result == \x27success\x27 && needs\.policy\.outputs\.docs-only == \x27true\x27/needs.policy.outputs.docs-only == \x27true\x27/' "$temporary_root/ci.yml"
expect_failure docs-only-skip-off-pull-request "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/github\.event_name != \x27pull_request\x27 \|\| //g' "$temporary_root/ci.yml"
expect_failure heavy-jobs-skip-off-pull-request "$temporary_root/ci.yml"

# The formatting step compares a pull request with its base, which needs history in the clone.
cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/(  policy:\n(?:.*\n)*?)          fetch-depth: 0\n/$1/' "$temporary_root/ci.yml"
expect_failure policy-checkout-without-history "$temporary_root/ci.yml"

# The SwiftLint step compares a pull request with its base, which needs history in the clone.
cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/(  installer:\n(?:.*\n)*?)          fetch-depth: 0\n/$1/' "$temporary_root/ci.yml"
expect_failure installer-checkout-without-history "$temporary_root/ci.yml"

# A release-path regression must fail the policy job before CI allocates the
# signing runner: a plain checkout name cannot resolve a revision-named mirror.
cp "$repo_root/Packaging/test-package-skeleton.sh" "$temporary_root/test-package-skeleton.sh"
perl -0pi -e 's#agent_core_checkout=\$\{BREWMDM_AGENT_CORE_ROOT:-\$\("\$repo_root/Scripts/resolve-agent-core-root\.sh"\)\}#agent_core_checkout=\${BREWMDM_AGENT_CORE_ROOT:-"\$repo_root/.build/checkouts/brewmdm-agent-core"}#' "$temporary_root/test-package-skeleton.sh"
expect_failure plain-checkout-regression "$repo_root/.github/workflows/ci.yml" "$temporary_root/test-package-skeleton.sh"

# Likewise, pin matching must remain delegated to the reader that accepts a
# mirror-rewritten identity, rather than reverting to the canonical spelling.
cp "$repo_root/Packaging/test-package-skeleton.sh" "$temporary_root/test-package-skeleton.sh"
perl -0pi -e 's#agent_core_revision=\$\("\$repo_root/Scripts/protocol-pinned-revision\.sh" "\$scratch_package_root/Package\.resolved" agent-core\)#agent_core_revision=\$(/usr/bin/grep -F brewmdm-agent-core "\$scratch_package_root/Package.resolved")#' "$temporary_root/test-package-skeleton.sh"
expect_failure plain-identity-regression "$repo_root/.github/workflows/ci.yml" "$temporary_root/test-package-skeleton.sh"

# ci-success covers the heavy jobs only: a dropped need must fail the checker.
cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/, packaging, swift-test\]/, packaging]/' "$temporary_root/ci.yml"
expect_failure dropped-ci-success-need "$temporary_root/ci.yml"

# The metadata jobs run in pr-metadata.yml under pr-metadata-success: each assertion the checker
# makes about them has a mutation against a copy of that file.
cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/needs: \[ac-evidence, backlog-freeze, pr-metadata\]/needs: [ac-evidence, backlog-freeze]/' "$temporary_root/pr-metadata.yml"
expect_failure dropped-metadata-need "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/needs: \[ac-evidence, backlog-freeze, pr-metadata\]/needs: [backlog-freeze, pr-metadata]/' "$temporary_root/pr-metadata.yml"
expect_failure dropped-ac-evidence-need "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/needs: \[ac-evidence, backlog-freeze, pr-metadata\]/needs: [ac-evidence, pr-metadata]/' "$temporary_root/pr-metadata.yml"
expect_failure dropped-backlog-freeze-need "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/ac-evidence\.yml\@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+/ac-evidence.yml\@main/' "$temporary_root/pr-metadata.yml"
expect_failure floating-ac-evidence-pin "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/pr-metadata\.yml\@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+/pr-metadata.yml\@main/' "$temporary_root/pr-metadata.yml"
expect_failure floating-metadata-pin "$temporary_root/pr-metadata.yml"

# pr-metadata.yml has no per-job event guard: pull_request is its only trigger and no job is
# conditional. A job gated off, or a second trigger, lets the sentinel pass without the check.
cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/^  ac-evidence:\n/  ac-evidence:\n    if: github.event_name == \x27push\x27\n/m' "$temporary_root/pr-metadata.yml"
expect_failure ac-evidence-runs-off-pull-request "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/^  backlog-freeze:\n/  backlog-freeze:\n    if: github.event_name == \x27push\x27\n/m' "$temporary_root/pr-metadata.yml"
expect_failure backlog-freeze-runs-off-pull-request "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/^  pr-metadata:\n/  pr-metadata:\n    if: github.event_name == \x27push\x27\n/m' "$temporary_root/pr-metadata.yml"
expect_failure metadata-runs-off-pull-request "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/^  pull_request:\n/  push:\n    branches: [main]\n  pull_request:\n/m' "$temporary_root/pr-metadata.yml"
expect_failure metadata-extra-trigger "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/      check-zizmor: true/      check-zizmor: false/' "$temporary_root/pr-metadata.yml"
expect_failure zizmor-off "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/      check-privacy: true/      check-privacy: false/' "$temporary_root/pr-metadata.yml"
expect_failure privacy-off "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/(  pr-metadata:\n(?:.*\n)*?      runs-on: )[^\n]*/${1}ubuntu-latest/' "$temporary_root/pr-metadata.yml"
expect_failure metadata-on-a-floating-hosted-image "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/(  ac-evidence:\n(?:.*\n)*?      runs-on: )[^\n]*/${1}arc-arm64/' "$temporary_root/pr-metadata.yml"
expect_failure ac-evidence-on-another-private-pool "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/      enforce-all-prs: true\n//' "$temporary_root/pr-metadata.yml"
expect_failure ac-evidence-not-enforced-on-all-prs "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/(      pull-requests: read\n    steps:)/      pull-requests: write\n    steps:/' "$temporary_root/pr-metadata.yml"
expect_failure metadata-extra-write-permission "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/^(  pr-metadata-success:\n(?:.*\n)*?    runs-on: )[^\n]*/${1}ubuntu-latest/m' "$temporary_root/pr-metadata.yml"
expect_failure metadata-sentinel-on-a-floating-hosted-image "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/ \|\| \[ "\$METADATA" != "success" \]//' "$temporary_root/pr-metadata.yml"
expect_failure metadata-sentinel-ignores-metadata-result "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/^  pull_request:/  pull_request_target:/m' "$temporary_root/pr-metadata.yml"
expect_failure metadata-privileged-pull-request-trigger "$temporary_root/pr-metadata.yml"

# Neither ci.yml nor pr-metadata.yml may list `edited`.
cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/types: \[opened, reopened, synchronize\]/types: [opened, edited, reopened, synchronize]/' "$temporary_root/ci.yml"
expect_failure ci-lists-edited-trigger "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/types: \[opened, reopened, synchronize\]/types: [opened, edited, reopened, synchronize]/' "$temporary_root/pr-metadata.yml"
expect_failure metadata-lists-edited-trigger "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/    types: \[opened, reopened, synchronize\]\n//' "$temporary_root/ci.yml"
expect_failure dropped-ci-types-filter "$temporary_root/ci.yml"

# The metadata jobs must not creep back into the heavy workflow.
cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^(  ci-success:)/  zizmor:\n    uses: rknightion\/.github\/.github\/workflows\/zizmor.yml\@main\n\n$1/m' "$temporary_root/ci.yml"
expect_failure metadata-job-back-in-ci "$temporary_root/ci.yml"

# The docs check stays, pinned, and fails on a page without its kind.
for mutation in \
  'docs-check-removed:s/^      - name: Check the docs\n        if: [^\n]*\n        uses: [^\n]*\n//m' \
  'docs-check-floating:s/(actions\/docs-check)\@[0-9a-f]{40} # v[0-9.]+/$1\@main/' \
  'docs-check-warns:s/(uses: [^\n]*actions\/docs-check[^\n]*\n)/$1        with:\n          page-kinds: warn\n/'; do
  cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
  perl -0pi -e "${mutation#*:}" "$temporary_root/ci.yml"
  expect_failure "${mutation%%:*}" "$temporary_root/ci.yml"
done

# A push to main must not cancel the running run before it, and a waiting run must give way to a
# newer push. A rerun must not be able to replace a newer waiting run.
for mutation in \
  'main-runs-cancel-each-other:s/^  group: .*\n  cancel-in-progress: .*\n/  group: ci-\x24{{ github.ref }}\n  cancel-in-progress: true\n/m' \
  'main-runs-never-give-way:s/ \|\| \(github\.event_name == .push. .*? .main.\)//' \
  'rerun-replaces-a-waiting-run:s/ && github\.run_attempt == 1//'; do
  cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
  perl -0pi -e "${mutation#*:}" "$temporary_root/ci.yml"
  expect_failure "${mutation%%:*}" "$temporary_root/ci.yml"
done

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^(  actionlint:\n)/$1    permissions:\n      pull-requests: write\n/m' "$temporary_root/ci.yml"
expect_failure extra-write-permission "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^(  ci-success:\n(?:.*\n)*?    runs-on: )[^\n]*/${1}ubuntu-latest/m' "$temporary_root/ci.yml"
expect_failure sentinel-on-a-floating-hosted-image "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^(  linux-neutral:\n(?:.*\n)*?    runs-on: )[^\n]*/${1}arc-arm64/m' "$temporary_root/ci.yml"
expect_failure linux-neutral-back-on-arc "$temporary_root/ci.yml"

# linux-neutral needs no arm64, so it must not drift back onto that pool, and its image must stay the
# linux/amd64 manifest (the digest below is the arm64 manifest it used before).
cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^(  linux-neutral:\n(?:.*\n)*?    runs-on: )[^\n]*/${1}ci-fleet-arm64/m' "$temporary_root/ci.yml"
expect_failure linux-neutral-back-on-arm64-pool "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/(library\/swift:6\.4\@sha256:)[0-9a-f]{64}/${1}fb14099c63f632939980d6575a57cd6e7782ebcb42f3f747ad91af699ec7f3a6/' "$temporary_root/ci.yml"
expect_failure linux-neutral-arm64-swift-image "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^(  linux-neutral:\n(?:.*\n)*?    runs-on: [^\n]*\n)/${1}    container: docker.io\/library\/swift:6.4\n/m' "$temporary_root/ci.yml"
expect_failure linux-neutral-as-container-job "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^(  installer-uninstall:\n(?:.*\n)*?    runs-on: )[^\n]*/${1}arc-arm64/m' "$temporary_root/ci.yml"
expect_failure installer-uninstall-back-on-arc "$temporary_root/ci.yml"

# Every workflow has assertions: a new file fails here until the checker knows it. The release
# workflow has its own checker.
for workflow_file in "$repo_root"/.github/workflows/*.y*ml; do
  case $workflow_file in
    */release-package.yml) ;;
    *) "$checker" "$workflow_file" ;;
  esac
done

# Only the release workflow may name the signing runner.
cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/jobs:\n/jobs:\n  extra:\n    runs-on: brewmdm-signing\n    steps:\n      - run: true\n/' "$temporary_root/ci.yml"
expect_failure ci-job-on-signing-runner "$temporary_root/ci.yml"

# Every job names the one hosted image fixed for it. Try each wrong value on the first job of each
# image, in every workflow that has it.
reject_runner() {
  runner_name=$1
  runner_file=$2
  runner_hosted=$3
  cp "$repo_root/.github/workflows/$runner_file.yml" "$temporary_root/$runner_file.yml"
  RUNNER_VALUE=$4 perl -0pi -e 's/^( +runs-on: )'"$runner_hosted"'$/$1$ENV{RUNNER_VALUE}/m' "$temporary_root/$runner_file.yml"
  expect_failure "runner-$runner_file-$runner_hosted-$runner_name" "$temporary_root/$runner_file.yml"
}
for pair in ci:ubuntu-24.04:ci-fleet-x64-small ci:xcode-27:macos-pool red-proof:xcode-27:macos-pool \
  pr-metadata:ubuntu-24.04:ci-fleet-x64-small workflow-policy:ubuntu-24.04:ci-fleet-x64-small; do
  file=${pair%%:*}
  labels=${pair#*:}
  hosted=${labels%%:*}
  private=${labels#*:}
  reject_runner private "$file" "$hosted" "$private"
  reject_runner conditional "$file" "$hosted" "\${{ github.event.repository.private && '$private' || '$hosted' }}"
  reject_runner other-hosted "$file" "$hosted" ubuntu-latest
  reject_runner signing-pool "$file" "$hosted" brewmdm-signing
  reject_runner array "$file" "$hosted" "[self-hosted, $private]"
  reject_runner group "$file" "$hosted" "{group: zoomies-private}"
  reject_runner matrix "$file" "$hosted" "\${{ matrix.runner }}"
done
reject_runner linux-image-on-a-mac-job ci xcode-27 ubuntu-24.04
reject_runner mac-image-on-a-linux-job ci ubuntu-24.04 xcode-27

# The hosted Mac image needs its Xcode selected and job-local build products.
reject_hosted_step() {
  for file in ci red-proof; do
    cp "$repo_root/.github/workflows/$file.yml" "$temporary_root/$file.yml"
    perl -0pi -e "$2" "$temporary_root/$file.yml"
    expect_failure "hosted-$1-$file" "$temporary_root/$file.yml"
  done
}
reject_hosted_step other-xcode 's/Xcode_27\.3\.app/Xcode.app/'
reject_hosted_step xcode-not-exported 's/^          echo "DEVELOPER_DIR=.*\n//m'
reject_hosted_step persistent-scratch 's#"\$(?:RUNNER_TEMP/swiftpm-scratch|GITHUB_WORKSPACE/\.build)"#"\$HOME/swiftpm-scratch"#'

# The focused red-proof runner dispatches arbitrary refs, so it keeps isolated scratch, pinned
# dependencies, zero-test rejection and env-only input passing.
red_proof="$repo_root/.github/workflows/red-proof.yml"
cp "$red_proof" "$temporary_root/red-proof.yml"
perl -0pi -e 's/^  workflow_dispatch:\n/  pull_request:\n  workflow_dispatch:\n/m' "$temporary_root/red-proof.yml"
expect_failure red-proof-pull-request-trigger "$temporary_root/red-proof.yml"

cp "$red_proof" "$temporary_root/red-proof.yml"
perl -0pi -e 's/ --filter "\$RUN_PATTERN"/ --filter "\x24{{ inputs.run_pattern }}"/' "$temporary_root/red-proof.yml"
expect_failure red-proof-raw-input-in-run "$temporary_root/red-proof.yml"

cp "$red_proof" "$temporary_root/red-proof.yml"
perl -0pi -e 's/b9b5e71852eac5a5b0fa29e8ea2bd36944585dd0/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' "$temporary_root/red-proof.yml"
expect_failure red-proof-changed-protocol-revision "$temporary_root/red-proof.yml"

cp "$red_proof" "$temporary_root/red-proof.yml"
perl -0pi -e 's/8ad2f670ca7a2d522160bb05b4df5bf8fde5ea0c/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' "$temporary_root/red-proof.yml"
expect_failure red-proof-changed-agent-core-revision "$temporary_root/red-proof.yml"

cp "$red_proof" "$temporary_root/red-proof.yml"
perl -0pi -e 's/            --disable-dependency-cache \\\n//' "$temporary_root/red-proof.yml"
expect_failure red-proof-drops-disable-dependency-cache "$temporary_root/red-proof.yml"

cp "$red_proof" "$temporary_root/red-proof.yml"
perl -0pi -e 's/swift test executed 0 tests/skipped check/' "$temporary_root/red-proof.yml"
expect_failure red-proof-drops-zero-test-check "$temporary_root/red-proof.yml"

cp "$red_proof" "$temporary_root/red-proof.yml"
perl -0pi -e 's/          export BREWMDM_PROTOCOL_ROOT="\$protocol_root"\n//' "$temporary_root/red-proof.yml"
expect_failure red-proof-drops-protocol-root-export "$temporary_root/red-proof.yml"

cp "$red_proof" "$temporary_root/red-proof.yml"
perl -0pi -e 's/      contents: read/      contents: write/' "$temporary_root/red-proof.yml"
expect_failure red-proof-write-permission "$temporary_root/red-proof.yml"

cp "$red_proof" "$temporary_root/red-proof.yml"
perl -0pi -e 's/\[1-4\]\[0-9\]\|50\)/[1-9][0-9]+)/' "$temporary_root/red-proof.yml"
expect_failure red-proof-unbounded-repeat "$temporary_root/red-proof.yml"

cp "$red_proof" "$temporary_root/red-proof.yml"
perl -0pi -e 's/ \|\| \{ echo "::error::Run [^}]*\}/ || true/' "$temporary_root/red-proof.yml"
expect_failure red-proof-ignores-a-failed-run "$temporary_root/red-proof.yml"

cp "$red_proof" "$temporary_root/red-proof.yml"
perl -0pi -e 's/run <= RUN_REPEAT/run <= 1/' "$temporary_root/red-proof.yml"
expect_failure red-proof-does-not-repeat "$temporary_root/red-proof.yml"

# The trusted lint reads a pull request as data: no other trigger, no write access, no secret, and
# none of its checks dropped.
reject_lint_mutation() {
  cp "$repo_root/.github/workflows/workflow-policy.yml" "$temporary_root/workflow-policy.yml"
  perl -0pi -e "$2" "$temporary_root/workflow-policy.yml"
  expect_failure "$1" "$temporary_root/workflow-policy.yml"
}
reject_lint_mutation lint-privileged-trigger 's/^  pull_request:/  pull_request_target:/m'
reject_lint_mutation lint-extra-trigger 's/^  pull_request:\n/  pull_request:\n  issue_comment:\n/m'
reject_lint_mutation lint-write-permission 's/^  contents: read\n/  contents: read\n  checks: write\n/m'
reject_lint_mutation lint-secret 's/^    steps:\n/    env:\n      FIXTURE: \x24\x7b\x7b secrets.FIXTURE_SECRET \x7d\x7d\n    steps:\n/m'
reject_lint_mutation lint-renamed 's/name: Trusted workflow lint/name: Workflow lint/'
reject_lint_mutation lint-persisted-credentials 's/persist-credentials: false/persist-credentials: true/'
reject_lint_mutation lint-floating-zizmor 's/(zizmor-action)\@[0-9a-f]{40} # v[0-9.]+/$1\@main/'
reject_lint_mutation lint-without-collector 's/^        run: ruby "\$RUNNER_TEMP\/workflow-policy\/collect\.rb"\n//m'
reject_lint_mutation lint-unchecked-merge 's/ \|\| \[ "\$head" != "\$HEAD_SHA" \]//'
reject_lint_mutation lint-event-base 's/^    steps:\n/    env:\n      BASE: \x24\x7b\x7b github.event.pull_request.base.sha \x7d\x7d\n    steps:\n/m'
reject_lint_mutation lint-engine-from-checkout 's/cat-file blob "\$BASE:/cat-file blob "HEAD:/'
reject_lint_mutation lint-without-self-test 's/^      - name: Prove independent pull request workflow policy\n.*//ms'

# Exercise the qualification fence on inert copies. No test runs the proof.
(
  fixture_repo="$temporary_root/qualification-repo"
  workflow_name=service-account-qualification.yml
  workflow_source="$repo_root/.github/workflows/$workflow_name"
  workflow_copy="$fixture_repo/.github/workflows/$workflow_name"
  harness_path=.github/qualification/ServiceAccountRemoval.swift
  mkdir -p "$fixture_repo/Scripts" "$fixture_repo/.github/workflows" \
    "$fixture_repo/.github/qualification" "$fixture_repo/other/.github/workflows"
  cp "$checker" "$fixture_repo/Scripts/check-ci-policy.sh"
  checker="$fixture_repo/Scripts/check-ci-policy.sh"
  cp "$workflow_source" "$workflow_copy"
  cp "$repo_root/$harness_path" "$fixture_repo/$harness_path"
  "$checker" "$workflow_copy"
  cp "$workflow_source" "$fixture_repo/other/.github/workflows/$workflow_name"
  expect_failure qualification-wrong-directory "$fixture_repo/other/.github/workflows/$workflow_name"
  cp "$workflow_source" "$fixture_repo/.github/workflows/other-qualification.yml"
  expect_failure qualification-wrong-name "$fixture_repo/.github/workflows/other-qualification.yml"

  reject_qualification_mutation() {
    mutation_name=$1
    perl -0pe "$2" "$workflow_source" >"$workflow_copy"
    if cmp -s "$workflow_source" "$workflow_copy"; then
      echo "policy mutation made no change: $mutation_name" >&2
      exit 1
    fi
    expect_failure "$mutation_name" "$workflow_copy"
  }

  reject_qualification_mutation qualification-auto-trigger 's/^on:\n/on:\n  push:\n/m'
  reject_qualification_mutation qualification-other-ref 's#refs/heads/main#refs/heads/other#'
  reject_qualification_mutation qualification-no-triggering-actor 's/github\.triggering_actor == \x27[^\x27]+\x27 && //'
  reject_qualification_mutation qualification-self-hosted-label 's/runs-on: xcode-27/runs-on: macos-pool/'
  reject_qualification_mutation qualification-no-hosted-runner-context 's/\$\{\{ runner\.environment \}\}/github-hosted/g'
  reject_qualification_mutation qualification-no-branch-ancestry 's#refs/remotes/origin/\)\x22#refs/\)\x22#'
  reject_qualification_mutation qualification-candidate-harness 's/github\.sha/inputs.source_sha/'
  reject_qualification_mutation qualification-persisted-credentials 's/persist-credentials: false/persist-credentials: true/'
  reject_qualification_mutation qualification-oidc 's/      contents: read/      contents: read\n      id-token: write/'
  reject_qualification_mutation qualification-privileged-before-gate 's/steps:\n/steps:\n      - run: sudo true\n/'
  cp "$workflow_source" "$workflow_copy"
  printf '\n// Unreviewed change to the root probe\n' >> "$fixture_repo/$harness_path"
  expect_failure qualification-unreviewed-harness "$workflow_copy"
  echo 'disposable qualification policy refused all mutations'
)

# Run the publisher's own shell against a stand-in GitHub API. The control plane refuses a release
# that lacks either package, and a release is immutable once published. The publisher runs on Linux
# and uses GNU tools, so this block does too.
if test "$(uname -s)" = Linux; then
  python3 -I - "$repo_root/.github/workflows/publish-package.yml" <<'PY'
import hashlib, io, json, os, subprocess, sys, tempfile, textwrap, zipfile
from pathlib import Path

body = textwrap.dedent(Path(sys.argv[1]).read_text().partition("\n        run: |\n")[2])
repository = "m7kni/brewmdm-macos-agent"
sha = "0123456789abcdef0123456789abcdef01234567"

fake_gh = '''#!/usr/bin/env python3
import hashlib, json, os, sys
from pathlib import Path
root = Path(os.environ["FIXTURE_DIR"])
fixture = json.loads((root / "fixture.json").read_text())
args = sys.argv[2:]
method = args[args.index("--method") + 1] if "--method" in args else "GET"
path = next(a for a in args if a.startswith(("repos/", "https://")))
assets = root / "assets.json"
uploaded = json.loads(assets.read_text()) if assets.exists() else []
def release(draft):
    return {"id": 7, "tag_name": fixture["tag"], "draft": draft, "prerelease": False, "immutable": not draft,
            "upload_url": "https://uploads.github.com/" + fixture["api"] + "/releases/7/assets{?name,label}",
            "assets": uploaded + (fixture["extra_assets"] if uploaded else [])}
if method == "POST" and path.startswith("https://uploads.github.com/"):
    data = Path(args[args.index("--input") + 1]).read_bytes()
    name = path.partition("?name=")[2]
    uploaded.append({"name": name, "state": "uploaded", "digest": "sha256:" + hashlib.sha256(data).hexdigest()})
    assets.write_text(json.dumps(uploaded))
elif method == "POST":
    (root / "drafted").touch()
    print(json.dumps(release(True)))
elif method == "PATCH":
    (root / "published").touch()
elif path.endswith("/zip"):
    sys.stdout.buffer.write((root / "artifact.zip").read_bytes())
elif "/actions/artifacts/" in path:
    print(json.dumps(fixture["artifact"]))
elif path.endswith("/release-package.yml"):
    print(1)
elif "/actions/runs/" in path:
    print(json.dumps(fixture["run"]))
elif "/commits/tags/" in path:
    print(fixture["sha"])
elif path.endswith("per_page=100"):
    print("[[]]")
elif path.endswith("/releases/7"):
    print(json.dumps(release(not (root / "published").exists())))
elif path == fixture["api"]:
    print("public")
else:
    sys.exit("unexpected gh request")
'''

def publish(wave="1", omit=None, bad_sidecar=False, extra_assets=()):
    version = f"1.2.3-wave.{wave}.{sha[:7]}"
    package = f"BrewMDM-{version}-production.pkg"
    preparation = f"BrewMDM-Homebrew-Preparation-{version}-production.pkg"
    files = {}
    for name in (package, preparation):
        files[name] = name.encode()
        files[name + ".sha256"] = f"{hashlib.sha256(files[name]).hexdigest()}  {name}\n".encode()
    if bad_sidecar:
        files[preparation + ".sha256"] = f"{'0' * 64}  {preparation}\n".encode()
    digest = hashlib.sha256(files[package]).hexdigest()
    files[package + ".provenance.json"] = json.dumps({
        "schemaVersion": "brewmdm.release-provenance/v1", "build": {"variant": "production"},
        "source": {"repository": repository, "revision": sha},
        "package": {"identifier": "app.brewmdm.agent.production", "filename": package,
                    "version": version + "-production", "sha256": digest, "byteSize": len(files[package])}}).encode()
    files[package + ".broad.endpoint-update-manifest.json"] = json.dumps({
        "channel": "stable", "rolloutRing": "broad", "packageIdentifier": "app.brewmdm.agent.production",
        "releaseVersion": version + "-production"}).encode()
    if omit is not None:
        del files[preparation + omit]
    archive = io.BytesIO()
    with zipfile.ZipFile(archive, "w") as bundle:
        for name, data in files.items():
            bundle.writestr(name, data)
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        (root / "artifact.zip").write_bytes(archive.getvalue())
        (root / "gh").write_text(fake_gh)
        (root / "gh").chmod(0o755)
        (root / "fixture.json").write_text(json.dumps({
            "api": "repos/" + repository, "tag": "v" + version, "sha": sha, "extra_assets": list(extra_assets),
            "artifact": {"workflow_run": {"id": 2, "head_sha": sha}, "expired": False,
                         "name": "brewmdm-macos-agent-production-" + sha,
                         "digest": "sha256:" + hashlib.sha256(archive.getvalue()).hexdigest()},
            "run": {"workflow_id": 1, "repository": {"full_name": repository},
                    "head_repository": {"full_name": repository}, "head_branch": "main",
                    "event": "workflow_dispatch", "actor": {"login": "maintainer"},
                    "triggering_actor": {"login": "maintainer"}, "status": "completed",
                    "conclusion": "success", "head_sha": sha}}))
        environment = {"PATH": f"{root}:{os.environ['PATH']}", "TMPDIR": directory, "FIXTURE_DIR": directory,
                       "GITHUB_REPOSITORY": repository, "GITHUB_ACTOR": "maintainer", "VERSION": version,
                       "ARTIFACT_ID": "3", "EXPECTED_SHA256": digest}
        result = subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", body],
                                env=environment, capture_output=True, text=True, timeout=60)
        assets = root / "assets.json"
        names = sorted(a["name"] for a in json.loads(assets.read_text())) if assets.exists() else []
        expected = sorted(n + suffix for n in (package, preparation) for suffix in ("", ".sha256"))
        return result, names, expected, (root / "drafted").exists(), (root / "published").exists()

def require(condition, message, result):
    if not condition:
        sys.exit(f"publisher behaviour: {message}\n{result.stdout}{result.stderr}")

result, names, expected, drafted, published = publish()
require(names == expected, f"expected assets {expected}, uploaded {names}", result)
require(result.returncode == 0 and published, "a qualified build was not published", result)
for case, arguments in (("no preparation package", {"omit": ""}), ("no preparation checksum", {"omit": ".sha256"}),
                        ("wrong preparation checksum", {"bad_sidecar": True}), ("wave zero", {"wave": "0"})):
    result, names, expected, drafted, published = publish(**arguments)
    require(result.returncode != 0 and not drafted, f"{case} reached a draft release", result)
result, names, expected, drafted, published = publish(
    extra_assets=[{"name": "extra", "state": "uploaded", "digest": "sha256:" + "0" * 64}])
require(result.returncode != 0 and drafted and not published, "a fifth asset was published", result)
print("publisher behaviour passed")
PY
fi

# Only this repository's exact publisher path earns its hosted-runner exception.
# Mutate inert copies behind the same checker entry point, never a workflow in the repository.
(
  publisher_repo="$temporary_root/publisher-repo"
  publisher_source="$repo_root/.github/workflows/publish-package.yml"
  publisher_copy="$publisher_repo/.github/workflows/publish-package.yml"
  mkdir -p "$publisher_repo/Scripts" "$publisher_repo/.github/workflows" "$publisher_repo/other/.github/workflows"
  cp "$checker" "$publisher_repo/Scripts/check-ci-policy.sh"
  checker="$publisher_repo/Scripts/check-ci-policy.sh"
  cp "$publisher_source" "$publisher_copy"
  "$checker" "$publisher_copy"
  (cd "$publisher_repo" && Scripts/check-ci-policy.sh .github/workflows/publish-package.yml)

  cp "$publisher_source" "$publisher_repo/.github/workflows/other-publisher.yml"
  expect_failure publisher-wrong-name "$publisher_repo/.github/workflows/other-publisher.yml"
  cp "$publisher_source" "$publisher_repo/other/.github/workflows/publish-package.yml"
  expect_failure publisher-wrong-directory "$publisher_repo/other/.github/workflows/publish-package.yml"
  echo 'publisher policy refused both wrong paths'

  reject_publisher_mutation() {
    mutation_name=$1
    perl -0pe "$2" "$publisher_source" >"$publisher_copy"
    if cmp -s "$publisher_source" "$publisher_copy"; then
      echo "policy mutation made no change: $mutation_name" >&2
      exit 1
    fi
    expect_failure "$mutation_name" "$publisher_copy"
    printf 'publisher policy refused %s\n' "$mutation_name"
  }

  reject_publisher_mutation publisher-extra-runner 's/^jobs:\n/jobs:\n  extra:\n    runs-on: ubuntu-26.04\n    steps:\n      - run: true\n/m'
  reject_publisher_mutation publisher-matrix 's/^    runs-on: ubuntu-26\.04$/    strategy:\n      matrix:\n        slot: [one, two]\n    runs-on: ubuntu-26.04/m'
  reject_publisher_mutation publisher-signing-runner 's/^    runs-on: ubuntu-26\.04$/    runs-on: brewmdm-signing/m'
  # A step guard still lets GitHub allocate the runner; the guard belongs to the job.
  reject_publisher_mutation publisher-guard-moved-to-step '
    s/^(    if: >-\n(?:      [^\n]*\n)+)(    runs-on:.*?^      - name: [^\n]*\n)/
      my ($guard, $step) = ($1, $2); $guard =~ s{^(.+)}{    $1}mg; $step . $guard/mse'
  reject_publisher_mutation publisher-extra-trigger 's/^on:\n/on:\n  push:\n/m'
  reject_publisher_mutation publisher-no-dispatch 's/^  workflow_dispatch:/  workflow_call:/m'
  reject_publisher_mutation publisher-private 's/(toJSON\(github\.event\.repository\.private\) == )\x27false\x27/${1}\x27true\x27/'
  reject_publisher_mutation publisher-other-repository 's/m7kni\/brewmdm-macos-agent/example\/agent/'
  reject_publisher_mutation publisher-other-branch 's#refs/heads/main#refs/heads/other#'
  reject_publisher_mutation publisher-other-actor 's/(github\.actor == )\x27[^\x27]+\x27/${1}\x27someone-else\x27/'
  reject_publisher_mutation publisher-other-triggering-actor 's/(github\.triggering_actor == )\x27[^\x27]+\x27/${1}\x27someone-else\x27/'
  reject_publisher_mutation publisher-rerun 's/github\.run_attempt == 1/github.run_attempt >= 1/'
  reject_publisher_mutation publisher-no-confirmation 's/ && inputs\.immutable_releases_confirmed//'
  reject_publisher_mutation publisher-checkout 's/^    steps:\n/    steps:\n      - uses: actions\/checkout\@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1\n/m'
  reject_publisher_mutation publisher-secret 's/github\.token/secrets.FIXTURE_SECRET/'
  reject_publisher_mutation publisher-global-write 's/^permissions: \{\}/permissions: write-all/m'
  reject_publisher_mutation publisher-extra-permission 's/^      contents: write$/      contents: write\n      id-token: write/m'
  reject_publisher_mutation publisher-actions-write 's/^      actions: read$/      actions: write/m'
  reject_publisher_mutation publisher-without-preparation-assets 's/ "\$preparation" "\$preparation\.sha256"\)$/)/m'
  reject_publisher_mutation publisher-without-preparation-checksum 's/^          printf [^\n]*"\$preparation\.sha256" \|\| fail [^\n]*\n//m'
  reject_publisher_mutation publisher-open-asset-count 's/length == 4/length >= 2/'
  reject_publisher_mutation publisher-body-without-visibility-readback 's/^          .*gh api .*\.visibility.*\n//m'
  reject_publisher_mutation publisher-extra-shell-command 's/^(          set -euo pipefail)$/$1\n          printf "extra command\\n"/m'
)

# release-please earns its secrets and its OIDC token on its exact path only, with its exact bytes.
(
  release_repo="$temporary_root/release-please-repo"
  release_source="$repo_root/.github/workflows/release-please.yml"
  release_copy="$release_repo/.github/workflows/release-please.yml"
  mkdir -p "$release_repo/Scripts" "$release_repo/.github/workflows" "$release_repo/other/.github/workflows"
  cp "$checker" "$release_repo/Scripts/check-ci-policy.sh"
  checker="$release_repo/Scripts/check-ci-policy.sh"
  cp "$release_source" "$release_copy"
  "$checker" "$release_copy"
  # A Renovate bump of either action still passes.
  perl -0pe 's/\@[0-9a-f]{40} # v[0-9.]+$/\@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa # v99.0.0/mg' "$release_source" >"$release_copy"
  if cmp -s "$release_source" "$release_copy"; then
    echo 'policy mutation made no change: release-please-action-bump' >&2
    exit 1
  fi
  "$checker" "$release_copy"

  cp "$release_source" "$release_repo/.github/workflows/other-release.yml"
  expect_failure release-please-wrong-name "$release_repo/.github/workflows/other-release.yml"
  cp "$release_source" "$release_repo/other/.github/workflows/release-please.yml"
  expect_failure release-please-wrong-directory "$release_repo/other/.github/workflows/release-please.yml"

  reject_release_please_mutation() {
    mutation_name=$1
    perl -0pe "$2" "$release_source" >"$release_copy"
    if cmp -s "$release_source" "$release_copy"; then
      echo "policy mutation made no change: $mutation_name" >&2
      exit 1
    fi
    expect_failure "$mutation_name" "$release_copy"
  }

  reject_release_please_mutation release-please-pr-trigger 's/^on:\n/on:\n  pull_request:\n/m'
  reject_release_please_mutation release-please-other-ref 's#refs/heads/main#refs/heads/other#'
  reject_release_please_mutation release-please-write-permission 's/^      contents: read\n/      contents: write\n/m'
  reject_release_please_mutation release-please-other-runner 's/runs-on: ubuntu-24\.04/runs-on: brewmdm-signing/'
  reject_release_please_mutation release-please-other-secret 's/secrets\.TS_WIF_AUDIENCE/secrets.FIXTURE_SECRET/'
  reject_release_please_mutation release-please-other-permission-set 's/(permission-set: ).*/${1}fixture/'
  reject_release_please_mutation release-please-floating-action 's/(release-please-action)\@[0-9a-f]{40} # v[0-9.]+/$1\@main/'
  reject_release_please_mutation release-please-extra-step 's/^    steps:\n/    steps:\n      - run: true\n/m'
  echo 'release-please policy refused all mutations'
)

# Renovate has to move the policy pins with the workflows. A matcher that reads nothing, or a pin
# no matcher reads, leaves a bump that fails the policy.
python3 -I - "$repo_root" <<'PY'
import json
import re
import sys
from pathlib import Path

root = Path(sys.argv[1])
paths = [p.relative_to(root).as_posix() for p in [*root.glob("Scripts/*.sh"), *root.glob(".github/workflows/*.yml")]]
read = {}
for manager in json.loads((root / "renovate.json").read_text())["customManagers"]:
    files = [p for p in paths if any(re.search(f.strip("/"), p) for f in manager["managerFilePatterns"])]
    found = 0
    for pattern in manager["matchStrings"]:
        for path in files:
            for match in re.finditer(pattern.replace("(?<", "(?P<"), (root / path).read_text()):
                found += 1
                read.setdefault(path, []).append(match.span())
    if not found:
        sys.exit(f"renovate matcher reads nothing: {manager['matchStrings'][0]}")

for path in ("Scripts/check-ci-policy.sh", "Scripts/check-release-workflow-policy.sh"):
    for pin in re.finditer(r"[\w.-]+/[\w./-]+@[0-9a-f]{40}", (root / path).read_text()):
        if not any(start < pin.end() and pin.start() < end for start, end in read.get(path, [])):
            sys.exit(f"no renovate matcher reads {pin.group().split('@')[0]} in {path}")
PY

echo 'private dependency CI policy tests passed'
