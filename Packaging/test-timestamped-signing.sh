#!/bin/sh
set -eu

# Apple's secure timestamp server is a network dependency of every `--timestamp`
# signing call, and the release path makes eleven of them with no retry. Wave 75
# lost its single authorised dispatch to exactly that: attempt 1 died in
# `pkgbuild` with -67882, and the rerun died signing `brewmdm-command-observer`
# with the same error, after both had paid for a full repository gate.
#
# These pin the two properties that make the retry safe to have at all: a
# timestamp failure is retried, and every other signing failure still fails on
# the first attempt. A retry that swallowed a missing identity or a rejected
# entitlement would be worse than no retry, because it would ship an unsigned or
# wrongly signed article after hiding the reason.

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
helper="$repo_root/Packaging/timestamped-signing.sh"
test -f "$helper"

temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-timestamped-signing.XXXXXX")
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM

counter="$temporary_root/attempts"

# A stand-in for codesign/pkgbuild: fails with the message in $2 until it has
# been called $1 times, then succeeds. The call count is kept on disk because the
# helper runs it in the same shell but the assertions read it afterwards.
make_flaky_tool() {
    tool_path=$1
    failures=$2
    message=$3
    cat >"$tool_path" <<FLAKY
#!/bin/sh
count=\$(cat "$counter")
count=\$((count + 1))
echo "\$count" > "$counter"
if [ "\$count" -le "$failures" ]; then
    echo "$message" >&2
    exit 1
fi
echo "signed"
exit 0
FLAKY
    chmod +x "$tool_path"
}

reset_counter() {
    echo 0 > "$counter"
}

fail() {
    echo "FAIL: $1" >&2
    exit 1
}

# The helper sleeps between attempts. A real backoff would make this gate take
# minutes, so the tests drive it to the shortest interval the contract allows.
export BREWMDM_SIGNING_TIMESTAMP_BACKOFF_SECONDS=0

# 1. A single transient timestamp failure is retried and the signing succeeds.
reset_counter
make_flaky_tool "$temporary_root/flaky" 1 'A timestamp was expected but was not found.'
export BREWMDM_SIGNING_TIMESTAMP_ATTEMPTS=3
if ! (. "$helper"; brewmdm_run_timestamped_signing "$temporary_root/flaky") \
    >"$temporary_root/stdout" 2>"$temporary_root/stderr"; then
    cat "$temporary_root/stderr" >&2
    fail 'a single timestamp failure was not retried'
fi
test "$(cat "$counter")" = 2 || fail "expected exactly 2 attempts, got $(cat "$counter")"
grep -q signed "$temporary_root/stdout" || fail 'the successful attempt output was not preserved'

# 2. The retry budget is finite: a timestamp server that never recovers fails.
reset_counter
make_flaky_tool "$temporary_root/flaky" 99 'A timestamp was expected but was not found.'
export BREWMDM_SIGNING_TIMESTAMP_ATTEMPTS=3
if (. "$helper"; brewmdm_run_timestamped_signing "$temporary_root/flaky") \
    >"$temporary_root/stdout" 2>"$temporary_root/stderr"; then
    fail 'a permanently unavailable timestamp server was reported as success'
fi
test "$(cat "$counter")" = 3 || fail "expected exactly 3 attempts, got $(cat "$counter")"
grep -q 'timestamp' "$temporary_root/stderr" \
    || fail 'the exhaustion message does not name the timestamp server'

# 3. THE IMPORTANT ONE. A non-timestamp signing failure is not retried. Retrying
#    a missing identity wastes the dispatch budget the retry exists to protect,
#    and retrying a rejected entitlement risks shipping the wrong article.
reset_counter
make_flaky_tool "$temporary_root/flaky" 1 'error: The specified item could not be found in the keychain.'
export BREWMDM_SIGNING_TIMESTAMP_ATTEMPTS=3
if (. "$helper"; brewmdm_run_timestamped_signing "$temporary_root/flaky") \
    >"$temporary_root/stdout" 2>"$temporary_root/stderr"; then
    fail 'a keychain failure was retried into a false success'
fi
test "$(cat "$counter")" = 1 \
    || fail "a non-timestamp failure must not be retried, got $(cat "$counter") attempts"
grep -q 'could not be found in the keychain' "$temporary_root/stderr" \
    || fail 'the original failure output was swallowed'

# 4. The other phrasing Apple emits for the same condition is also retried.
reset_counter
make_flaky_tool "$temporary_root/flaky" 1 'The timestamp service is not available.'
export BREWMDM_SIGNING_TIMESTAMP_ATTEMPTS=3
if ! (. "$helper"; brewmdm_run_timestamped_signing "$temporary_root/flaky") \
    >"$temporary_root/stdout" 2>"$temporary_root/stderr"; then
    cat "$temporary_root/stderr" >&2
    fail 'an unavailable timestamp service was not retried'
fi
test "$(cat "$counter")" = 2 || fail "expected exactly 2 attempts, got $(cat "$counter")"

# 5. A tool that succeeds first time is run exactly once. The retry must not
#    double-sign an article that was already signed correctly.
reset_counter
make_flaky_tool "$temporary_root/flaky" 0 'unused'
export BREWMDM_SIGNING_TIMESTAMP_ATTEMPTS=3
(. "$helper"; brewmdm_run_timestamped_signing "$temporary_root/flaky") \
    >"$temporary_root/stdout" 2>"$temporary_root/stderr"
test "$(cat "$counter")" = 1 || fail "expected exactly 1 attempt, got $(cat "$counter")"

# 6. Arguments reach the tool unchanged, including the word-split keychain
#    option the callers rely on.
reset_counter
cat >"$temporary_root/echoing" <<'ECHOING'
#!/bin/sh
printf '%s\n' "$@"
ECHOING
chmod +x "$temporary_root/echoing"
(. "$helper"; brewmdm_run_timestamped_signing "$temporary_root/echoing" \
    --force --keychain /tmp/some.keychain --sign 'Developer ID Application: A B (C)') \
    >"$temporary_root/stdout" 2>"$temporary_root/stderr"
test "$(cat "$temporary_root/stdout")" = "--force
--keychain
/tmp/some.keychain
--sign
Developer ID Application: A B (C)" || {
    cat "$temporary_root/stdout" >&2
    fail 'arguments were not passed through unchanged'
}

# 7. A malformed attempt count is refused at source. Left unvalidated it would
#    not compare in the exhaustion test, so a timestamp server that stayed down
#    would retry forever inside a release job.
reset_counter
make_flaky_tool "$temporary_root/flaky" 99 'A timestamp was expected but was not found.'
# An EMPTY value is deliberately not in this list: ${VAR:-4} treats it as unset
# and falls back to the bounded default, which is the safe outcome already.
for bad_attempts in 'lots' '-1' '3x' '0'; do
    if (BREWMDM_SIGNING_TIMESTAMP_ATTEMPTS="$bad_attempts"; export BREWMDM_SIGNING_TIMESTAMP_ATTEMPTS
        . "$helper"; brewmdm_run_timestamped_signing "$temporary_root/flaky") \
        >"$temporary_root/stdout" 2>"$temporary_root/stderr"; then
        fail "attempts='$bad_attempts' was accepted"
    fi
    grep -q 'BREWMDM_SIGNING_TIMESTAMP_ATTEMPTS' "$temporary_root/stderr" \
        || fail "attempts='$bad_attempts' did not name the offending variable"
done
test "$(cat "$counter")" = 0 \
    || fail 'a malformed attempt count reached the signing tool instead of failing first'

# A malformed backoff is refused the same way.
if (BREWMDM_SIGNING_TIMESTAMP_BACKOFF_SECONDS=soon; export BREWMDM_SIGNING_TIMESTAMP_BACKOFF_SECONDS
    . "$helper"; brewmdm_run_timestamped_signing "$temporary_root/flaky") \
    >"$temporary_root/stdout" 2>"$temporary_root/stderr"; then
    fail 'a malformed backoff was accepted'
fi
grep -q 'BREWMDM_SIGNING_TIMESTAMP_BACKOFF_SECONDS' "$temporary_root/stderr" \
    || fail 'the malformed backoff did not name the offending variable'

# 8. Called with no command at all, the helper refuses instead of "succeeding"
#    at signing nothing.
if (. "$helper"; brewmdm_run_timestamped_signing) \
    >"$temporary_root/stdout" 2>"$temporary_root/stderr"; then
    fail 'signing nothing was reported as success'
fi
grep -q 'needs a command to run' "$temporary_root/stderr" \
    || fail 'the empty invocation did not say why it refused'

echo 'timestamped signing retry checks passed'
