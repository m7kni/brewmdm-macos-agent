# shellcheck shell=sh
# Sourced, never executed. Callers: Packaging/build-package.sh and
# Packaging/sign-daemon-bundle.sh.
#
# Every `codesign --timestamp`, `pkgbuild --sign` and `productbuild --sign` call
# contacts Apple's secure timestamp server, so a single release makes eleven
# network calls that can each fail on their own. Until wave 75 none of them was
# retried, and a release costs a full repository gate before the first signature
# is attempted: run 33169696175 paid for that gate twice and produced no package,
# failing once in `pkgbuild` and once on `brewmdm-command-observer`, both with
# `A timestamp was expected but was not found`. That exhausted the wave's only
# authorised dispatch and left BMA-0056 unable to start.
#
# Retry ONLY the timestamp failure. A missing identity, a rejected entitlement or
# a keychain that cannot be read must still fail on the first attempt: those are
# deterministic, so retrying them spends the dispatch budget this exists to
# protect, and a retry loop that hid them could ship a wrongly signed article.

# Attempts include the first, so 3 means one signing call and up to two retries.
brewmdm_signing_timestamp_attempts=${BREWMDM_SIGNING_TIMESTAMP_ATTEMPTS:-4}
brewmdm_signing_timestamp_backoff=${BREWMDM_SIGNING_TIMESTAMP_BACKOFF_SECONDS:-5}

# Validate the bounds here rather than inside the loop. A non-numeric attempt
# count would make `[ "$attempt" -ge "$attempts" ]` fail rather than compare, the
# exhaustion branch would never be taken, and a timestamp server that is simply
# down would retry forever inside a release job - the opposite of what this is
# for. Fail loudly at source instead, before anything is signed.
case $brewmdm_signing_timestamp_attempts in
    ''|*[!0-9]*)
        echo "brewmdm: BREWMDM_SIGNING_TIMESTAMP_ATTEMPTS must be a positive integer, got '$brewmdm_signing_timestamp_attempts'" >&2
        exit 64
        ;;
esac
test "$brewmdm_signing_timestamp_attempts" -ge 1 || {
    echo "brewmdm: BREWMDM_SIGNING_TIMESTAMP_ATTEMPTS must be at least 1" >&2
    exit 64
}
case $brewmdm_signing_timestamp_backoff in
    ''|*[!0-9]*)
        echo "brewmdm: BREWMDM_SIGNING_TIMESTAMP_BACKOFF_SECONDS must be a non-negative integer, got '$brewmdm_signing_timestamp_backoff'" >&2
        exit 64
        ;;
esac

# The two phrasings Apple emits for an unreachable or refusing timestamp server.
# Matched against the tool's own stderr, never against the command line, so the
# `--timestamp` flag the callers always pass cannot be mistaken for a failure.
brewmdm_signing_timestamp_pattern='A timestamp was expected but was not found|The timestamp service is not available|timestamp service is not available'

brewmdm_run_timestamped_signing() {
    # With no arguments `"$@"` expands to nothing, the shell runs an empty
    # command, and this would return success having signed absolutely nothing.
    # In a signing path a silent no-op is the worst available failure.
    test "$#" -ge 1 || {
        echo 'brewmdm: brewmdm_run_timestamped_signing needs a command to run' >&2
        return 64
    }
    brewmdm_signing_attempt=1
    brewmdm_signing_delay=$brewmdm_signing_timestamp_backoff
    brewmdm_signing_log=$(mktemp "${TMPDIR:-/tmp}/brewmdm-signing-attempt.XXXXXX")

    while :; do
        if "$@" 2>"$brewmdm_signing_log"; then
            cat "$brewmdm_signing_log" >&2
            rm -f -- "$brewmdm_signing_log"
            return 0
        fi

        if ! grep -qE "$brewmdm_signing_timestamp_pattern" "$brewmdm_signing_log"; then
            # Not a timestamp problem. Surface it exactly as the tool wrote it
            # and fail now, so the reader sees the real cause on attempt one.
            cat "$brewmdm_signing_log" >&2
            rm -f -- "$brewmdm_signing_log"
            return 1
        fi

        if [ "$brewmdm_signing_attempt" -ge "$brewmdm_signing_timestamp_attempts" ]; then
            cat "$brewmdm_signing_log" >&2
            rm -f -- "$brewmdm_signing_log"
            echo "brewmdm: Apple's timestamp server did not answer for $1 after $brewmdm_signing_attempt attempts" >&2
            return 1
        fi

        cat "$brewmdm_signing_log" >&2
        echo "brewmdm: timestamp attempt $brewmdm_signing_attempt of $brewmdm_signing_timestamp_attempts failed for $1; retrying in ${brewmdm_signing_delay}s" >&2
        sleep "$brewmdm_signing_delay"
        brewmdm_signing_attempt=$((brewmdm_signing_attempt + 1))
        brewmdm_signing_delay=$((brewmdm_signing_delay * 2))
    done
}
