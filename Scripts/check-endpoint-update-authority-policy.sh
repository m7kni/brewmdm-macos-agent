#!/bin/sh
set -eu

fail() {
  echo 'endpoint update authority policy failed' >&2
  exit 1
}

test "$#" -eq 2 || fail
manifest=$1
source_root=$2
test -f "$manifest" || fail
test -d "$source_root" || fail

dependency_block=$(awk '
  /^let endpointUpdateDependencies:/ { capture = 1 }
  /^let package = Package\(/ { capture = 0 }
  capture { print }
' "$manifest" | tr -d '[:space:]')
expected_dependencies='letendpointUpdateDependencies:[Target.Dependency]=[.product(name:"BrewMDMProtocol",package:"protocol"),]+(buildVariant=="test"?[.product(name:"BrewMDMProtocolTestTrust",package:"protocol"),]:[])'
test "$dependency_block" = "$expected_dependencies" || fail

if grep -ERq \
  'BrewMDMXPC|BrewMDMRootHelper|BrewMDMServiceLifecycle|BrewMDMMacOSProcess|BrewMDMDaemon|BrewMDMReportingTransport|/usr/sbin/installer|(^|[^[:alnum:]_])Process([^[:alnum:]_]|$)|NSTask|posix_spawn|execv|system[[:space:]]*\(|NSXPC|mach_service|executable(URL|Path)' \
  "$source_root"; then
  fail
fi

echo 'endpoint update authority policy passed'
