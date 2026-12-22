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
      cmp -s "$repo_root/.github/workflows/trigger-docs-sync.yml" "$workflow"; } && \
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

"$checker" "$repo_root/.github/workflows/ci.yml"
"$checker" "$repo_root/.github/workflows/pr-metadata.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/27\|28\|29\|\[3-9\]\[0-9\]\|\[1-9\]\[0-9\]\[0-9\]/26|28|29|[3-9][0-9]|[1-9][0-9][0-9]/g' "$temporary_root/ci.yml"
expect_failure macos-26-floor-check "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/macos-pool/macos-26-intel/' "$temporary_root/ci.yml"
expect_failure non-arm64-runner "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^  linux-neutral:\n.*?(?=^  installer:)//ms' "$temporary_root/ci.yml"
expect_failure missing-linux-neutral-job "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/(library\/swift:6\.4\@sha256:)[0-9a-f]{64}/${1}aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' "$temporary_root/ci.yml"
expect_failure changed-linux-neutral-swift-image-digest "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/7f0642708a1e306bb7ff789448a36340e0367fc6/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' "$temporary_root/ci.yml"
expect_failure changed-protocol-revision "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/6fd1ae98332a774abe0b370898ee1ea82a3f1d1c/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' "$temporary_root/ci.yml"
expect_failure changed-agent-core-revision "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/          fetch-depth: 0\n//' "$temporary_root/ci.yml"
expect_failure shallow-protocol-checkout "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/variant: \[production, test\]/variant: [production]/' "$temporary_root/ci.yml"
expect_failure dropped-test-build-variant "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^        run: just reclaim-disk$/        run: true/m' "$temporary_root/ci.yml"
expect_failure missing-disk-reclamation "$temporary_root/ci.yml"

cp "$repo_root/justfile" "$temporary_root/justfile"
perl -0pi -e 's/^    Scripts\/reclaim-ci-disk\.test\.sh\n//m; s/\z/\n# decoy recipe must not satisfy policy\ndecoy-reclaim:\n    Scripts\/reclaim-ci-disk.test.sh\n/' "$temporary_root/justfile"
expect_failure missing-disk-reclamation-test "$repo_root/.github/workflows/ci.yml" "" "$temporary_root/justfile"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/ --disable-dependency-cache//g' "$temporary_root/ci.yml"
expect_failure shared-swiftpm-dependency-cache "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/BREWMDM_PROTOCOL_DEPLOY_KEY/WRONG_DEPLOY_KEY/' "$temporary_root/ci.yml"
expect_failure changed-secret-authority "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/BREWMDM_AGENT_CORE_DEPLOY_KEY/WRONG_DEPLOY_KEY/' "$temporary_root/ci.yml"
expect_failure changed-agent-core-secret-authority "$temporary_root/ci.yml"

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
perl -0pi -e 's/ssh-strict: true/ssh-strict: false/' "$temporary_root/ci.yml"
expect_failure disabled-strict-ssh "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/ssh-strict: true/ssh-strict: true\n          token: \x24\x7b\x7b secrets.SECOND_SECRET \x7d\x7d/' "$temporary_root/ci.yml"
expect_failure second-secret "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/persist-credentials: false/persist-credentials: true/' "$temporary_root/ci.yml"
expect_failure persisted-credentials "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's#test "\$\(command -v just\)" = /usr/local/bin/just#test "\$(command -v just)" = /usr/bin/just#' "$temporary_root/ci.yml"
expect_failure changed-baked-just-path "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's#if \[ "\$\{just_path\}" != /usr/local/bin/just \]; then#if [ "\$\{just_path\}" != /usr/bin/just ]; then#' "$temporary_root/ci.yml"
expect_failure changed-actionlint-baked-just-path "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/if \[ "\$\{actionlint_have\}" != "v1\.7\.12" \]; then/if [ "${actionlint_have}" != "v0.0.0" ]; then/' "$temporary_root/ci.yml"
expect_failure changed-baked-actionlint-version "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's#(  actionlint:\n)#$1      - name: Reinstall task tools\n        run: go install example.invalid/actionlint\n#' "$temporary_root/ci.yml"
expect_failure duplicate-runner-tool-install "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's#^        run: just lint-workflows$#        run: true#m' "$temporary_root/ci.yml"
expect_failure skipped-actionlint "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/cache_slot=\$\{RUNNER_NAME%-\*\}/cache_slot=shared/' "$temporary_root/ci.yml"
expect_failure shared-swiftpm-scratch-slot "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/scratch_path_preexisted=%s/scratch_path_preexisted_wrong=%s/' "$temporary_root/ci.yml"
expect_failure missing-swiftpm-scratch-observability "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's#\$cache_root/\.brewmdm-swiftpm#\$RUNNER_TEMP/brewmdm-swiftpm#' "$temporary_root/ci.yml"
expect_failure nonpersistent-swiftpm-scratch-root "$temporary_root/ci.yml"

# The runner's persistent folder must stay the scratch root when it is set: a job that ignores it
# is cold on every runner that wipes the account home after each job.
cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/cache_root=\$ZOOMIES_CACHE_DIR/cache_root=\$HOME/' "$temporary_root/ci.yml"
expect_failure swiftpm-scratch-ignores-zoomies-cache-dir "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/if test -n "\$\{ZOOMIES_CACHE_DIR:-\}"; then/if false; then/' "$temporary_root/ci.yml"
expect_failure swiftpm-scratch-never-reads-zoomies-cache-dir "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/            cache_root=\$HOME\n/            cache_root=\$RUNNER_TEMP\n/' "$temporary_root/ci.yml"
expect_failure swiftpm-scratch-fallback-not-account-home "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/ zoomies_cache_dir_used=%s//' "$temporary_root/ci.yml"
expect_failure swiftpm-scratch-log-drops-cache-dir-use "$temporary_root/ci.yml"

# A pull request must not share main's namespace, and must not share one with another pull request.
cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/push:refs\/heads\/main\|workflow_dispatch:refs\/heads\/main\)/push:refs\/heads\/main|workflow_dispatch:refs\/heads\/main|pull_request:*)/' "$temporary_root/ci.yml"
expect_failure pull-request-shares-main-swiftpm-namespace "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/trust_namespace="isolated-pr-\$PR_NUMBER"/trust_namespace=trusted-main/' "$temporary_root/ci.yml"
expect_failure pull-request-swiftpm-namespace-is-main "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/trust_namespace="isolated-pr-\$PR_NUMBER"/trust_namespace=isolated-pr/' "$temporary_root/ci.yml"
expect_failure pull-requests-share-one-swiftpm-namespace "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/            pull_request:\*\)\n.*?              ;;\n//s' "$temporary_root/ci.yml"
expect_failure pull-request-swiftpm-namespace-arm-removed "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/                \x27\x27\|\*\[!0-9\]\*\) exit 1 ;;\n/                \x27\x27) exit 1 ;;\n/' "$temporary_root/ci.yml"
expect_failure pull-request-number-not-validated "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/trust_namespace="isolated-pr-\$PR_NUMBER"/trust_namespace="isolated-pr-\x24\x7b\x7b github.event.pull_request.number \x7d\x7d"/' "$temporary_root/ci.yml"
expect_failure pull-request-number-interpolated-into-script "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/          PR_NUMBER: \$\{\{ github.event.pull_request.number \}\}\n/          PR_NUMBER: 0\n/' "$temporary_root/ci.yml"
expect_failure pull-request-number-not-from-event "$temporary_root/ci.yml"

# First match wins in a case: a catch-all above the pull request arm would take every pull request.
cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/(            pull_request:\*\)\n(?:.*\n){4}              ;;\n)(            \*\)\n.*\n              ;;\n)/$2$1/' "$temporary_root/ci.yml"
expect_failure swiftpm-catch-all-before-pull-request-arm "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/(            push:refs\/heads\/main\|workflow_dispatch:refs\/heads\/main\)\n.*\n              ;;\n)(            pull_request:\*\)\n(?:.*\n){4}              ;;\n)/$2$1/' "$temporary_root/ci.yml"
expect_failure swiftpm-pull-request-arm-before-main "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/trust_namespace=trusted-main/trust_namespace=shared/' "$temporary_root/ci.yml"
expect_failure shared-untrusted-swiftpm-scratch "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/--scratch-path "\$SWIFTPM_SCRATCH_PATH" //' "$temporary_root/ci.yml"
expect_failure missing-swiftpm-scratch-path "$temporary_root/ci.yml"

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
    $0 == recipe ":" { in_recipe = 1; print; next }
    in_recipe && /^[a-z][a-z0-9_-]*([^:]*)?:/ { in_recipe = 0 }
    in_recipe && !dropped && $0 == drop { dropped = 1; next }
    { print }
  ' "$repo_root/justfile" > "$temporary_root/justfile"
}

for recipe in policy policy-macos installer-check uninstall-check packaging-check; do
  awk -v recipe="$recipe" '
    $0 == recipe ":" { in_recipe = 1; next }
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

# The gate recipe and the variant recipe CI mirrors cannot lose a leg or a dependency.
cp "$repo_root/justfile" "$temporary_root/justfile"
perl -0pi -e 's/ test build variant-check packaging-check/ test build packaging-check/' "$temporary_root/justfile"
expect_failure gate-drops-variant-check "$repo_root/.github/workflows/ci.yml" "" "$temporary_root/justfile"

cp "$repo_root/justfile" "$temporary_root/justfile"
perl -0pi -e 's/(variant-check variant=env\([^\n]*\)): build/$1:/' "$temporary_root/justfile"
expect_failure variant-check-without-build "$repo_root/.github/workflows/ci.yml" "" "$temporary_root/justfile"

# The packaging job runs the build-variant check, once per variant, after the packaging gate.
cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/      # The gate builds the release configuration.*?\n      - name: Check the compiled build variant\n.*?done\n\n//s' "$temporary_root/ci.yml"
expect_failure missing-variant-check-step "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/for variant in production test; do/for variant in production; do/' "$temporary_root/ci.yml"
expect_failure variant-check-skips-test-variant "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/            BREWMDM_BUILD_VARIANT="\$variant" just variant-check/            just variant-check/' "$temporary_root/ci.yml"
expect_failure variant-check-ignores-variant "$temporary_root/ci.yml"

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
perl -0pi -e 's#agent_core_revision=\$\("\$repo_root/Scripts/protocol-pinned-revision\.sh" "\$test_package_root/Package\.resolved" agent-core\)#agent_core_revision=\$(/usr/bin/grep -F brewmdm-agent-core "\$test_package_root/Package.resolved")#' "$temporary_root/test-package-skeleton.sh"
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
perl -0pi -e 's/(  pr-metadata:\n(?:.*\n)*?      runs-on: )ci-fleet-x64-small/${1}ubuntu-latest/' "$temporary_root/pr-metadata.yml"
expect_failure metadata-off-the-fleet "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/(  pr-metadata:\n(?:.*\n)*?      harden: )false/${1}true/' "$temporary_root/pr-metadata.yml"
expect_failure metadata-hardened-on-self-hosted "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/(  ac-evidence:\n(?:.*\n)*?      runs-on: )ci-fleet-x64-small/$1arc-arm64/' "$temporary_root/pr-metadata.yml"
expect_failure ac-evidence-off-the-fleet "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/      enforce-all-prs: true\n//' "$temporary_root/pr-metadata.yml"
expect_failure ac-evidence-not-enforced-on-all-prs "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/(      pull-requests: read\n    steps:)/      pull-requests: write\n    steps:/' "$temporary_root/pr-metadata.yml"
expect_failure metadata-extra-write-permission "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/^(  pr-metadata-success:\n(?:.*\n)*?    runs-on: )ci-fleet-x64-small/${1}ubuntu-latest/m' "$temporary_root/pr-metadata.yml"
expect_failure moved-metadata-sentinel-off-ephemeral-runner "$temporary_root/pr-metadata.yml"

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

# A close merge must not cancel the run of the main commit before it.
cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^  group: .*\n  cancel-in-progress: .*\n/  group: ci-\x24{{ github.ref }}\n  cancel-in-progress: true\n/m' "$temporary_root/ci.yml"
expect_failure main-runs-cancel-each-other "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^(  actionlint:\n)/$1    permissions:\n      pull-requests: write\n/m' "$temporary_root/ci.yml"
expect_failure extra-write-permission "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^(  ci-success:\n(?:.*\n)*?    runs-on: )ci-fleet-x64-small/${1}ubuntu-latest/m' "$temporary_root/ci.yml"
expect_failure moved-sentinel-off-ephemeral-runner "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^(  linux-neutral:\n(?:.*\n)*?    runs-on: )ci-fleet-x64-medium/${1}arc-arm64/m' "$temporary_root/ci.yml"
expect_failure linux-neutral-back-on-arc "$temporary_root/ci.yml"

# linux-neutral needs no arm64, so it must not drift back onto that pool, and its image must stay the
# linux/amd64 manifest (the digest below is the arm64 manifest it used before).
cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^(  linux-neutral:\n(?:.*\n)*?    runs-on: )ci-fleet-x64-medium/${1}ci-fleet-arm64/m' "$temporary_root/ci.yml"
expect_failure linux-neutral-back-on-arm64-pool "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/(library\/swift:6\.4\@sha256:)[0-9a-f]{64}/${1}fb14099c63f632939980d6575a57cd6e7782ebcb42f3f747ad91af699ec7f3a6/' "$temporary_root/ci.yml"
expect_failure linux-neutral-arm64-swift-image "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^(  linux-neutral:\n(?:.*\n)*?    runs-on: ci-fleet-x64-medium\n)/${1}    container: docker.io\/library\/swift:6.4\n/m' "$temporary_root/ci.yml"
expect_failure linux-neutral-as-container-job "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^(  installer-uninstall:\n(?:.*\n)*?    runs-on: )ci-fleet-x64-medium/${1}arc-arm64/m' "$temporary_root/ci.yml"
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

# The focused red-proof runner dispatches arbitrary refs, so it keeps isolated scratch, pinned
# dependencies, zero-test rejection and env-only input passing.
red_proof="$repo_root/.github/workflows/red-proof.yml"
cp "$red_proof" "$temporary_root/red-proof.yml"
perl -0pi -e 's/^  workflow_dispatch:\n/  pull_request:\n  workflow_dispatch:\n/m' "$temporary_root/red-proof.yml"
expect_failure red-proof-pull-request-trigger "$temporary_root/red-proof.yml"

cp "$red_proof" "$temporary_root/red-proof.yml"
perl -0pi -e 's/trust_namespace="isolated-\$GITHUB_RUN_ID-\$GITHUB_RUN_ATTEMPT"/trust_namespace=trusted-main/' "$temporary_root/red-proof.yml"
expect_failure red-proof-uses-trusted-main-scratch "$temporary_root/red-proof.yml"

cp "$red_proof" "$temporary_root/red-proof.yml"
perl -0pi -e 's/ --filter "\$RUN_PATTERN"/ --filter "\x24{{ inputs.run_pattern }}"/' "$temporary_root/red-proof.yml"
expect_failure red-proof-raw-input-in-run "$temporary_root/red-proof.yml"

cp "$red_proof" "$temporary_root/red-proof.yml"
perl -0pi -e 's/7f0642708a1e306bb7ff789448a36340e0367fc6/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' "$temporary_root/red-proof.yml"
expect_failure red-proof-changed-protocol-revision "$temporary_root/red-proof.yml"

cp "$red_proof" "$temporary_root/red-proof.yml"
perl -0pi -e 's/6fd1ae98332a774abe0b370898ee1ea82a3f1d1c/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' "$temporary_root/red-proof.yml"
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

# The docs sync job holds an OIDC token: no pull request trigger, no repository code.
docs_sync="$repo_root/.github/workflows/trigger-docs-sync.yml"
cp "$docs_sync" "$temporary_root/docs-sync.yml"
perl -0pi -e 's/^  workflow_dispatch:\n/  workflow_dispatch:\n  pull_request:\n/m' "$temporary_root/docs-sync.yml"
expect_failure docs-sync-pull-request-trigger "$temporary_root/docs-sync.yml"

cp "$docs_sync" "$temporary_root/docs-sync.yml"
perl -0pi -e 's/^    if: github\.repository == .*\n//m' "$temporary_root/docs-sync.yml"
expect_failure docs-sync-without-repository-guard "$temporary_root/docs-sync.yml"

cp "$docs_sync" "$temporary_root/docs-sync.yml"
perl -0pi -e 's/^    steps:\n/    steps:\n      - run: true\n/m' "$temporary_root/docs-sync.yml"
expect_failure docs-sync-runs-a-script "$temporary_root/docs-sync.yml"

cp "$docs_sync" "$temporary_root/docs-sync.yml"
perl -0pi -e 's/(broker-token)\@[0-9a-f]{40} # v[0-9.]+/$1\@main/' "$temporary_root/docs-sync.yml"
expect_failure docs-sync-floating-action "$temporary_root/docs-sync.yml"

cp "$docs_sync" "$temporary_root/docs-sync.yml"
perl -0pi -e 's/^permissions: \{\}\n\n//m' "$temporary_root/docs-sync.yml"
expect_failure docs-sync-without-top-level-permissions "$temporary_root/docs-sync.yml"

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
  reject_publisher_mutation publisher-body-without-visibility-readback 's/^          .*gh api .*\.visibility.*\n//m'
  reject_publisher_mutation publisher-extra-shell-command 's/^(          set -euo pipefail)$/$1\n          printf "extra command\\n"/m'
)

echo 'private dependency CI policy tests passed'
