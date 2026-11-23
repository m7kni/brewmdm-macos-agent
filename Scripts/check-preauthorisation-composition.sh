#!/bin/sh
set -eu

# Pre-authorised enrolment custody is gated off in production until it is
# accepted: the install lifecycle must not run the handoff and the daemon must
# compose the absent consumer. Usage: check-preauthorisation-composition.sh
# <install lifecycle main.swift> <daemon main.swift>

fail() {
    echo 'pre-authorisation composition policy failed' >&2
    exit 1
}

test "$#" -eq 2 || fail
lifecycle_source=$1
daemon_source=$2
test -f "$lifecycle_source" || fail
test -f "$daemon_source" || fail
if grep -Fq 'DarwinBrewMDMPreauthorisationHandoff' "$lifecycle_source"; then fail; fi
if grep -Fq 'DarwinBrewMDMPreauthorisationConsumer' "$daemon_source"; then fail; fi
test "$(grep -Fc 'preauthorisationConsumer: BrewMDMAbsentPreauthorisationConsumer()' "$daemon_source")" -eq 1 || fail

echo 'pre-authorisation composition policy passed'
