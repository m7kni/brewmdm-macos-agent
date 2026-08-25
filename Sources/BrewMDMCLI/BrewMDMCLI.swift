import BrewMDMBuild
import BrewMDMXPC
import Darwin
import Foundation

public enum BrewMDMCLICommand: Equatable, Sendable {
    case status
    case doctor
    case exportDiagnostics

    public static func parse(arguments: [String]) throws -> Self {
        switch arguments {
        case ["status"]: .status
        case ["doctor"]: .doctor
        case ["export-diagnostics"]: .exportDiagnostics
        default: throw BrewMDMCLIError.invalidInvocation
        }
    }
}

public struct BrewMDMDoctorCheck: Equatable, Sendable {
    public let name: String
    public let passed: Bool
    public let detail: String
}

public struct BrewMDMDoctorCLI: Sendable {
    private let client: any BrewMDMDaemonStatusRequesting
    private let isExecutable: @Sendable (String) -> Bool

    public init(
        client: any BrewMDMDaemonStatusRequesting,
        isExecutable: @escaping @Sendable (String) -> Bool = {
            FileManager.default.isExecutableFile(atPath: $0)
        }
    ) {
        self.client = client
        self.isExecutable = isExecutable
    }

    public func run() async -> BrewMDMEnrollmentStatusCLIResult {
        let snapshot = try? await client.status()
        let checks = Self.checks(
            snapshot: snapshot,
            containmentLaunchable: isExecutable(
                "/Library/Application Support/BrewMDM/BrewMDMContainment.app/Contents/MacOS/brewmdm-containment"
            ),
            pathShimIntact: isExecutable(
                "/Library/Application Support/BrewMDM/brew-command-launcher"
            ),
            homebrewReachable: [
                "/opt/homebrew/bin/brew",
                "/usr/local/bin/brew",
            ].contains(where: isExecutable)
        )
        let output = checks.map {
            "\($0.passed ? "PASS" : "FAIL") \($0.name): \($0.detail)"
        }.joined(separator: "\n") + "\n"
        return BrewMDMEnrollmentStatusCLIResult(
            standardOutput: output,
            exitStatus: checks.allSatisfy(\.passed) ? EXIT_SUCCESS : EXIT_FAILURE
        )
    }

    public static func checks(
        snapshot: BrewMDMDaemonStatusSnapshot?,
        containmentLaunchable: Bool,
        pathShimIntact: Bool,
        homebrewReachable: Bool
    ) -> [BrewMDMDoctorCheck] {
        let enrolled = snapshot?.state == .enrolled
        let policyTrust = snapshot?.state == .enrolled
            && snapshot?.blockingReason != .policyTrustUnavailable
            && snapshot?.blockingReason != .policyAuthorityChanged
        return [
            .init(name: "daemon-running-and-enrolled", passed: enrolled,
                  detail: enrolled ? "daemon replied enrolled" : "daemon did not reply enrolled"),
            .init(name: "policy-trust-state-present", passed: policyTrust,
                  detail: policyTrust ? "trusted policy is active" : "trusted policy is unavailable"),
            .init(name: "containment-executor-launchable", passed: containmentLaunchable,
                  detail: containmentLaunchable ? "fixed executable is launchable" : "fixed executable is unavailable"),
            .init(name: "path-shim-intact", passed: pathShimIntact,
                  detail: pathShimIntact ? "package-owned shim exists" : "package-owned shim is unavailable"),
            .init(name: "homebrew-reachable", passed: homebrewReachable,
                  detail: homebrewReachable ? "fixed Homebrew executable exists" : "Homebrew executable is unavailable"),
            .init(name: "control-plane-reachable", passed: snapshot?.lastCheckInAt != nil,
                  detail: snapshot?.lastCheckInAt != nil ? "daemon reports a successful check-in" : "no successful check-in is reported"),
        ]
    }
}

public enum BrewMDMCLIError: Error, Equatable, Sendable {
    case invalidInvocation
}

public enum BrewMDMCLIResult: Equatable, Sendable {
    case available
    case denied
    case unavailable
    case invalidInvocation
}

public struct BrewMDMCLI: Sendable {
    private let client: any BrewMDMRootHelperStatusRequesting

    public init(client: any BrewMDMRootHelperStatusRequesting) {
        self.client = client
    }

    public func run(arguments: [String]) async -> BrewMDMCLIResult {
        guard (try? BrewMDMCLICommand.parse(arguments: arguments)) == .status else {
            return .invalidInvocation
        }
        do {
            return try await client.status() == .available ? .available : .denied
        } catch {
            return .unavailable
        }
    }
}

public struct BrewMDMEnrollmentStatusCLIResult: Equatable, Sendable {
    public let standardOutput: String
    public let exitStatus: Int32

    public init(standardOutput: String, exitStatus: Int32) {
        self.standardOutput = standardOutput
        self.exitStatus = exitStatus
    }
}

public struct BrewMDMEnrollmentStatusCLI: Sendable {
    private let client: any BrewMDMDaemonStatusRequesting

    public init(client: any BrewMDMDaemonStatusRequesting) {
        self.client = client
    }

    public func run() async -> BrewMDMEnrollmentStatusCLIResult {
        do {
            return Self.present(try await client.status())
        } catch {
            return BrewMDMEnrollmentStatusCLIResult(
                standardOutput: "build variant: \(BrewMDMAgentBuild.variant.rawValue)\nunavailable\n",
                exitStatus: EXIT_FAILURE
            )
        }
    }

    private static func present(
        _ snapshot: BrewMDMDaemonStatusSnapshot
    ) -> BrewMDMEnrollmentStatusCLIResult {
        let variant = "build variant: \(snapshot.buildVariant.rawValue)\n"
        switch snapshot.state {
        case .starting:
            return BrewMDMEnrollmentStatusCLIResult(
                standardOutput: variant + "enrollment starting\n",
                exitStatus: EXIT_SUCCESS
            )
        case .enrolled:
            return BrewMDMEnrollmentStatusCLIResult(
                standardOutput: variant + "enrolled\n",
                exitStatus: EXIT_SUCCESS
            )
        case .enrolledNotConverging:
            guard let reason = snapshot.blockingReason else {
                return BrewMDMEnrollmentStatusCLIResult(
                    standardOutput: variant + "unavailable\n",
                    exitStatus: EXIT_FAILURE
                )
            }
            return BrewMDMEnrollmentStatusCLIResult(
                standardOutput: variant + "enrolled but not converging: \(reason.rawValue)\n",
                exitStatus: EXIT_FAILURE
            )
        case .failedClosed:
            return BrewMDMEnrollmentStatusCLIResult(
                standardOutput: variant + "enrollment blocked\n",
                exitStatus: EXIT_FAILURE
            )
        case .awaitingApproval:
            guard let code = snapshot.locatorCode,
                  let uri = snapshot.verificationURI,
                  let expiry = snapshot.expiresAt
            else {
                return BrewMDMEnrollmentStatusCLIResult(
                    standardOutput: variant + "unavailable\n",
                    exitStatus: EXIT_FAILURE
                )
            }
            let rotation = snapshot.locatorRotated
                ? "Enrollment code rotated. The previous code is invalid.\n"
                : ""
            return BrewMDMEnrollmentStatusCLIResult(
                standardOutput: variant + rotation
                    + "Current enrollment code: \(code)\n"
                    + "Verification URL: \(uri)\n"
                    + "Expires at: \(expiry)\n"
                    + "A daemon restart replaces this code. "
                    + "Do not approve a code shown by an earlier status check.\n",
                exitStatus: EXIT_SUCCESS
            )
        }
    }
}
