#!/bin/sh
# Relay SwiftPM output unchanged while making a long-running test command
# observable on macOS, where the GNU timeout utility is not available.
set -u

if [ "$#" -eq 0 ]; then
    echo "usage: $0 <swift test command...>" >&2
    exit 64
fi

heartbeat_seconds=${BREWMDM_SWIFT_TEST_HEARTBEAT_SECONDS:-15}
case "$heartbeat_seconds" in
    ''|*[!0-9]*)
        echo "BREWMDM_SWIFT_TEST_HEARTBEAT_SECONDS must be a positive integer" >&2
        exit 64
        ;;
esac
if [ "$heartbeat_seconds" -eq 0 ]; then
    echo "BREWMDM_SWIFT_TEST_HEARTBEAT_SECONDS must be a positive integer" >&2
    exit 64
fi

temporary_directory=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-swift-test.XXXXXX") || exit 1
stdout_pipe="$temporary_directory/stdout"
stderr_pipe="$temporary_directory/stderr"
if ! mkfifo "$stdout_pipe" "$stderr_pipe"; then
    rm -f "$stdout_pipe" "$stderr_pipe"
    rmdir "$temporary_directory" 2>/dev/null || true
    exit 1
fi

test_pid=
stdout_tee_pid=
stderr_tee_pid=
heartbeat_pid=
cleanup() {
    test_status=$?
    trap - EXIT HUP INT TERM
    for pid in "$heartbeat_pid" "$stderr_tee_pid" "$stdout_tee_pid" "$test_pid"; do
        if [ -n "$pid" ]; then
            kill "$pid" 2>/dev/null || true
        fi
    done
    rm -f "$stdout_pipe" "$stderr_pipe"
    rmdir "$temporary_directory" 2>/dev/null || true
    exit "$test_status"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

tee < "$stdout_pipe" &
stdout_tee_pid=$!
tee < "$stderr_pipe" >&2 &
stderr_tee_pid=$!
"$@" > "$stdout_pipe" 2> "$stderr_pipe" &
test_pid=$!
(
    elapsed_seconds=0
    while kill -0 "$test_pid" 2>/dev/null; do
        sleep "$heartbeat_seconds"
        if kill -0 "$test_pid" 2>/dev/null; then
            elapsed_seconds=$((elapsed_seconds + heartbeat_seconds))
            printf '[swift-test-progress] still running after %ss (pid %s)\n' \
                "$elapsed_seconds" "$test_pid" >&2
        fi
    done
) &
heartbeat_pid=$!

wait "$test_pid"
test_status=$?
wait "$stdout_tee_pid"
stdout_tee_pid=
wait "$stderr_tee_pid"
stderr_tee_pid=
kill "$heartbeat_pid" 2>/dev/null || true
wait "$heartbeat_pid" 2>/dev/null || true
heartbeat_pid=
exit "$test_status"
