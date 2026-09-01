import Darwin
import Foundation

// INCOMPLETE, NON-SHIPPING BOUNDARY.
//
// This standalone executable preserves the compiled-probe seam for a later
// implementation pass. It deliberately performs no host inspection or
// mutation, never emits a passing criterion, and always exits EX_CONFIG after
// naming the checks that remain unimplemented. A successful build is not
// acceptance evidence. Packaging must not install or ship this product.
private struct IncompleteCheck {
    let name: String
    let reason: String
}

@main
struct BrewMDMConformanceProbe {
    static func main() {
        guard CommandLine.arguments.count == 1 else {
            print("probe=wave83-conformance status=misuse reason=arguments-not-supported")
            Darwin.exit(EX_USAGE)
        }

        let checks: [IncompleteCheck]
        if geteuid() == 0 {
            checks = [
                IncompleteCheck(name: "bma-0054-ac2", reason: "reversible-store-round-trips-not-implemented"),
                IncompleteCheck(name: "bma-0054-ac3", reason: "metadata-corruption-checks-not-implemented"),
                IncompleteCheck(name: "bma-0054-ac4", reason: "exact-restoration-checks-not-implemented"),
            ]
        } else if currentAccountName() == "brewmdm" {
            checks = [
                IncompleteCheck(name: "bma-0052-ac2", reason: "durable-store-exercise-not-implemented"),
                IncompleteCheck(name: "bma-0052-ac3", reason: "root-override-rejection-evidence-not-recorded"),
                IncompleteCheck(name: "bma-0052-ac4", reason: "metadata-corruption-checks-not-implemented"),
                IncompleteCheck(name: "bma-0053-ac1", reason: "production-initializer-checks-not-implemented"),
                IncompleteCheck(name: "bma-0053-ac2", reason: "pre-spawn-and-native-brew-checks-not-implemented"),
                IncompleteCheck(name: "bma-0053-ac3", reason: "cleanup-transition-checks-not-implemented"),
                IncompleteCheck(name: "bma-0053-ac4", reason: "parent-replacement-host-check-not-implemented"),
            ]
        } else {
            print("probe=wave83-conformance status=misuse reason=requires-root-or-brewmdm")
            Darwin.exit(EX_USAGE)
        }

        print("probe=wave83-conformance status=incomplete shipping=disabled evidence=none")
        for check in checks {
            print("check=\(check.name) status=incomplete reason=\(check.reason)")
        }
        Darwin.exit(EX_CONFIG)
    }

    private static func currentAccountName() -> String? {
        guard let account = getpwuid(geteuid()) else { return nil }
        return String(cString: account.pointee.pw_name)
    }
}
