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
  manifest=$2
  source_root=$3
  if "$checker" "$manifest" "$source_root" >"$temporary_root/$name.stdout" 2>"$temporary_root/$name.stderr"; then
    echo "policy unexpectedly accepted $name" >&2
    exit 1
  fi
  test ! -s "$temporary_root/$name.stdout"
  test "$(cat "$temporary_root/$name.stderr")" = 'endpoint update authority policy failed'
}

"$checker" "$repo_root/Package.swift" "$repo_root/Sources/BrewMDMEndpointUpdate"

cp "$repo_root/Package.swift" "$temporary_root/Package.swift"
perl -0pi -e 's/(let endpointUpdateDependencies: \[Target\.Dependency\] = \[)/$1\n    "BrewMDMXPC",/' "$temporary_root/Package.swift"
expect_failure xpc-dependency "$temporary_root/Package.swift" "$repo_root/Sources/BrewMDMEndpointUpdate"

mkdir "$temporary_root/source"
cp "$repo_root"/Sources/BrewMDMEndpointUpdate/*.swift "$temporary_root/source/"
printf '%s\n' 'import BrewMDMXPC' >>"$temporary_root/source/EndpointUpdateDeliveryClient.swift"
expect_failure xpc-import "$repo_root/Package.swift" "$temporary_root/source"

cp "$repo_root"/Sources/BrewMDMEndpointUpdate/*.swift "$temporary_root/source/"
printf '%s\n' 'let forbidden = "/usr/sbin/installer"' >>"$temporary_root/source/EndpointUpdateDeliveryClient.swift"
expect_failure installer-path "$repo_root/Package.swift" "$temporary_root/source"

cp "$repo_root"/Sources/BrewMDMEndpointUpdate/*.swift "$temporary_root/source/"
printf '%s\n' 'let forbidden = Process()' >>"$temporary_root/source/EndpointUpdateDeliveryClient.swift"
expect_failure process-launch "$repo_root/Package.swift" "$temporary_root/source"

cp "$repo_root"/Sources/BrewMDMEndpointUpdate/*.swift "$temporary_root/source/"
printf '%s\n' 'let forbidden = try Process.run(URL(fileURLWithPath: "/bin/sh"), arguments: [])' >>"$temporary_root/source/EndpointUpdateDeliveryClient.swift"
expect_failure process-run-launch "$repo_root/Package.swift" "$temporary_root/source"

echo 'endpoint update authority policy tests passed'
