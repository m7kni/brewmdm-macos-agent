#!/bin/sh
set -eu

# Check the production entry points without launching a privileged process.
# Usage: check-preauthorisation-composition.sh <installer> <daemon> <root helper>
fail() {
    echo "pre-authorisation composition policy failed: $1" >&2
    exit 1
}

test "$#" -eq 3 || fail 'expected three entry points'
# Bound the check to the callback in the production install arm.
awk '/^[[:space:]]*case \.install:/{install=1} /^[[:space:]]*case \.uninstall:/{install=0}
     install && /^[[:space:]]*try lifecycle\.install \{$/{callback=1}
     install && callback && /^[[:space:]]*try DarwinBrewMDMPreauthorisationHandoff\(\)\.install\(\)$/{handoff++}
     callback && /^[[:space:]]*\}$/{callback=0}
     END{exit handoff != 1}' "$1" || fail 'installer handoff missing'

grep -Eq '^[[:space:]]*preauthorisationConsumer: DarwinBrewMDMPreauthorisationConsumer\(\),' "$2" \
    || fail 'daemon consumer missing'
if grep -Fq 'BrewMDMAbsentPreauthorisationConsumer(' "$2"; then fail 'daemon uses absent consumer'; fi

grep -Eq '^[[:space:]]*let prepareBindingStore = DarwinBrewMDMPreauthorisedPrepareBindingStore\(' "$3" \
    && grep -Eq '^[[:space:]]*responseTrust = DarwinBrewMDMEnrollmentResponseTrustStore\(' "$3" \
    && awk '/^[[:space:]]*prepareSigner: BrewMDMPreauthorisedPrepareSigner\(/{signer=1}
            signer && /^[[:space:]]*bindingStore: prepareBindingStore,/{binding=1}
            signer && /^[[:space:]]*epochProvider: responseTrust,/{epochs=1}
            signer && /^[[:space:]]*\),/{signer=0}
            END{exit !(binding && epochs)}' "$3" \
    || fail 'root helper signed prepare custody missing'

echo 'pre-authorisation composition policy passed'
