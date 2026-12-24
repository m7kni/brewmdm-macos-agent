#!/bin/sh
set -eu

fail() {
  echo 'endpoint update authority policy failed' >&2
  exit 1
}

test "$#" -eq 0 || fail
repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
manifest="$repo_root/Package.swift"
source_root="$repo_root/Sources/BrewMDMEndpointUpdate"
version_root="$repo_root/Sources/BrewMDMReleaseVersion"
test -f "$manifest" || fail
test -d "$source_root" || fail
test -d "$version_root" || fail

dependency_block=$(awk '
  /^let endpointUpdateDependencies:/ { capture = 1 }
  /^let package = Package\(/ { capture = 0 }
  capture { print }
' "$manifest" | tr -d '[:space:]')
expected_dependencies='letendpointUpdateDependencies:[Target.Dependency]=[.product(name:"BrewMDMProtocol",package:"brewmdm-protocol"),]+(buildVariant=="test"?[.product(name:"BrewMDMProtocolTestTrust",package:"brewmdm-protocol"),]:[])'
test "$dependency_block" = "$expected_dependencies" || fail

target_block=$(awk '
  /^[[:space:]]*\.target\($/ { capture = 1; block = $0 "\n"; next }
  capture { block = block $0 "\n" }
  capture && /^[[:space:]]*\),[[:space:]]*$/ {
    if (block ~ /name:[[:space:]]*"BrewMDMEndpointUpdate"/) printf "%s", block
    capture = 0
    block = ""
  }
' "$manifest" | tr -d '[:space:]')
expected_target='.target(name:"BrewMDMEndpointUpdate",dependencies:["BrewMDMReleaseVersion"]+endpointUpdateDependencies,swiftSettings:variantSwiftSettings),'
test "$target_block" = "$expected_target" || fail

version_target=$(awk '/name:[[:space:]]*"BrewMDMReleaseVersion"/ { print }' "$manifest" | tr -d '[:space:]')
test "$version_target" = '.target(name:"BrewMDMReleaseVersion"),' || fail

source_symlink=$(find "$source_root" "$version_root" -type l -print -quit 2>/dev/null) || fail
test -z "$source_symlink" || fail

# This is a fail-closed lexical tripwire for direct authority surfaces. It does
# not claim semantic proof against reflection, generated spellings, or compiler defects.
forbidden_module_names='BrewMDMXPC|BrewMDMRootHelper|BrewMDMServiceLifecycle|BrewMDMMacOSProcess|BrewMDMDaemon|BrewMDMReportingTransport'
forbidden_execution_names='Process|NSTask|popen|fork|vfork|_Fork|forkpty|posix_spawn|posix_spawnp|execl|execle|execlp|execv|execve|execvp|execvP|execvpe|execveat|fexecve|system|syscall|wordexp|executableURL|executablePath'
forbidden_code_loading_names='dlopen|dlsym|NSAppleScript|NSWorkspace|CFBundleLoadExecutable'
forbidden_privilege_names='SMJobBless|AuthorizationExecuteWithPrivileges|NSXPCConnection|NSXPCListener|NSXPCInterface|xpc_connection_create|xpc_connection_create_mach_service|mach_service'
forbidden_identifier_names="$forbidden_module_names|$forbidden_execution_names|$forbidden_code_loading_names|$forbidden_privilege_names"
forbidden_identifier_pattern="(^|[^[:alnum:]_])($forbidden_identifier_names)([^[:alnum:]_]|$)"
scan_status=0
grep -ERq "$forbidden_identifier_pattern|/usr/sbin/installer" "$source_root" "$version_root" 2>/dev/null || scan_status=$?
case "$scan_status" in
  0) fail ;;
  1) ;;
  *) fail ;;
esac

echo 'endpoint update authority policy passed'
