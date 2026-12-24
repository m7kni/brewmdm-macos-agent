#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
checker="$repo_root/Scripts/check-endpoint-update-authority-policy.sh"
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-endpoint-update-authority.XXXXXX")
case "$temporary_root" in
  "${TMPDIR:-/tmp}"/brewmdm-endpoint-update-authority.*) ;;
  *) echo 'unexpected temporary path' >&2; exit 1 ;;
esac
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM

expect_failure() {
  name=$1
  candidate_checker=$2
  shift 2
  if "$candidate_checker" "$@" >"$temporary_root/$name.stdout" 2>"$temporary_root/$name.stderr"; then
    echo "policy unexpectedly accepted $name" >&2
    exit 1
  fi
  test ! -s "$temporary_root/$name.stdout"
  test "$(cat "$temporary_root/$name.stderr")" = 'endpoint update authority policy failed'
}

expect_success() {
  name=$1
  candidate_checker=$2
  if ! "$candidate_checker" >"$temporary_root/$name.stdout" 2>"$temporary_root/$name.stderr"; then
    echo "policy unexpectedly rejected $name" >&2
    exit 1
  fi
  test "$(cat "$temporary_root/$name.stdout")" = 'endpoint update authority policy passed'
  test ! -s "$temporary_root/$name.stderr"
}

fixture_root="$temporary_root/fixture"
fixture_source="$fixture_root/Sources/BrewMDMEndpointUpdate"
fixture_version="$fixture_root/Sources/BrewMDMReleaseVersion"
fixture_checker="$fixture_root/Scripts/check-endpoint-update-authority-policy.sh"
mkdir -p "$fixture_root/Scripts" "$fixture_source" "$fixture_version"
cp "$checker" "$fixture_checker"

reset_fixture() {
  cp "$repo_root/Package.swift" "$fixture_root/Package.swift"
  cp "$repo_root"/Sources/BrewMDMEndpointUpdate/*.swift "$fixture_source/"
  cp "$repo_root"/Sources/BrewMDMReleaseVersion/*.swift "$fixture_version/"
}

"$checker"

reset_fixture
perl -0pi -e 's/(let endpointUpdateDependencies: \[Target\.Dependency\] = \[)/$1\n    "BrewMDMXPC",/' "$fixture_root/Package.swift"
expect_failure xpc-dependency "$fixture_checker"

reset_fixture
perl -0pi -e 's/(name: "BrewMDMEndpointUpdate",\n            dependencies: [^\n]+,)/$1\n            path: "Sources\/UnscannedEndpointUpdate",/' "$fixture_root/Package.swift"
expect_failure target-path-rewire "$fixture_checker"

reset_fixture
perl -0pi -e 's/\.target\(name: "BrewMDMReleaseVersion"\)/.target(name: "BrewMDMReleaseVersion", dependencies: ["BrewMDMXPC"])/' "$fixture_root/Package.swift"
expect_failure version-target-dependency "$fixture_checker"

reset_fixture
printf '%s\n' 'import BrewMDMXPC' >>"$fixture_version/BrewMDMReleaseVersionOrdering.swift"
expect_failure version-source-import "$fixture_checker"

mkdir "$temporary_root/unscanned"
expect_failure source-root-rewire "$checker" "$repo_root/Package.swift" "$temporary_root/unscanned"

reset_fixture
printf '%s\n' 'import BrewMDMXPC' >>"$fixture_source/EndpointUpdateDeliveryClient.swift"
expect_failure xpc-import "$fixture_checker"

reset_fixture
printf '%s\n' 'let forbidden = "/usr/sbin/installer"' >>"$fixture_source/EndpointUpdateDeliveryClient.swift"
expect_failure installer-path "$fixture_checker"

reset_fixture
printf '%s\n' 'let forbidden = Process()' >>"$fixture_source/EndpointUpdateDeliveryClient.swift"
expect_failure process-launch "$fixture_checker"

reset_fixture
printf '%s\n' 'let forbidden = try Process.run(URL(fileURLWithPath: "/bin/sh"), arguments: [])' >>"$fixture_source/EndpointUpdateDeliveryClient.swift"
expect_failure process-run-launch "$fixture_checker"

reset_fixture
printf '%s\n' 'let forbidden = popen("/bin/sh", "r")' >>"$fixture_source/EndpointUpdateDeliveryClient.swift"
expect_failure popen-launch "$fixture_checker"

reset_fixture
printf '%s\n' 'let forbidden = fork()' >>"$fixture_source/EndpointUpdateDeliveryClient.swift"
expect_failure fork-launch "$fixture_checker"

reset_fixture
printf '%s\n' 'let forbidden = execl("/bin/sh", "sh", nil)' >>"$fixture_source/EndpointUpdateDeliveryClient.swift"
expect_failure execl-launch "$fixture_checker"

reset_fixture
printf '%s\n' 'let forbidden = execle("/bin/sh", "sh", nil)' >>"$fixture_source/EndpointUpdateDeliveryClient.swift"
expect_failure exec-family-launch "$fixture_checker"

reset_fixture
printf '%s\n' 'let forbidden = syscall(SYS_execve, 0, 0, 0)' >>"$fixture_source/EndpointUpdateDeliveryClient.swift"
expect_failure raw-syscall-launch "$fixture_checker"

reset_fixture
printf '%s\n' 'let forbidden = posix_spawnp(nil, nil, nil, nil, nil, nil)' >>"$fixture_source/EndpointUpdateDeliveryClient.swift"
expect_failure posix-spawn-launch "$fixture_checker"

reset_fixture
printf '%s\n' 'let forbidden = execvp(nil, nil)' >>"$fixture_source/EndpointUpdateDeliveryClient.swift"
expect_failure execvp-launch "$fixture_checker"

reset_fixture
printf '%s\n' 'let forbidden = system("/bin/sh")' >>"$fixture_source/EndpointUpdateDeliveryClient.swift"
expect_failure system-launch "$fixture_checker"

reset_fixture
printf '%s\n' 'let forbidden = NSTask()' >>"$fixture_source/EndpointUpdateDeliveryClient.swift"
expect_failure nstask-launch "$fixture_checker"

reset_fixture
printf '%s\n' 'let forbidden = dlopen("/tmp/caller-controlled.dylib", RTLD_NOW)' >>"$fixture_source/EndpointUpdateDeliveryClient.swift"
expect_failure dynamic-code-load "$fixture_checker"

reset_fixture
printf '%s\n' 'let processInfo = ProcessInfo.processInfo' >>"$fixture_source/EndpointUpdateDeliveryClient.swift"
expect_success process-complete-token "$fixture_checker"

reset_fixture
printf '%s\n' 'let popenResult = 0' >>"$fixture_source/EndpointUpdateDeliveryClient.swift"
expect_success popen-substring "$fixture_checker"

reset_fixture
printf '%s\n' 'let forklift = 0' >>"$fixture_source/EndpointUpdateDeliveryClient.swift"
expect_success fork-substring "$fixture_checker"

reset_fixture
printf '%s\n' 'let execversion = 1' >>"$fixture_source/EndpointUpdateDeliveryClient.swift"
expect_success exec-substring "$fixture_checker"

reset_fixture
printf '%s\n' 'var actions: posix_spawn_file_actions_t?' >>"$fixture_source/EndpointUpdateDeliveryClient.swift"
expect_success posix-spawn-substring "$fixture_checker"

reset_fixture
printf '%s\n' 'func ecosystem() {}' >>"$fixture_source/EndpointUpdateDeliveryClient.swift"
expect_success system-substring "$fixture_checker"

reset_fixture
mkdir "$fixture_source/unreadable"
chmod 000 "$fixture_source/unreadable"
expect_failure unreadable-source "$fixture_checker"
chmod 700 "$fixture_source/unreadable"

reset_fixture
chmod 000 "$fixture_source/EndpointUpdateStores.swift"
expect_failure unreadable-source-file "$fixture_checker"
chmod 644 "$fixture_source/EndpointUpdateStores.swift"

reset_fixture
ln -s "$fixture_root/absent.swift" "$fixture_source/Unscanned.swift"
expect_failure source-symlink "$fixture_checker"

echo 'endpoint update authority policy tests passed'
