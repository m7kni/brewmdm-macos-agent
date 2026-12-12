import BrewMDMBuild
import BrewMDMXPC
import Darwin
import Foundation

public enum BrewMDMCLICommand: Equatable, Sendable {
    case status
    case doctor
    case doctorJSON
    case exportDiagnostics
    /// The managed `brew` PATH launcher's forwarding entry point. The
    /// arguments are the user's own `brew` arguments, verb first.
    case brew([String])

    public static func parse(arguments: [String]) throws -> Self {
        if arguments.first == "brew" {
            return .brew(Array(arguments.dropFirst()))
        }
        switch arguments {
        case ["status"]: return .status
        case ["doctor"]: return .doctor
        case ["doctor", "--json"]: return .doctorJSON
        case ["export-diagnostics"]: return .exportDiagnostics
        default: throw BrewMDMCLIError.invalidInvocation
        }
    }
}

public struct BrewMDMDoctorCheck: Equatable, Sendable {
    public let name: String
    public let passed: Bool
    public let detail: String
    /// False for a check doctor did not run: it reports a NOTE and never
    /// counts toward the exit status, so an untested question is never a pass.
    public let tested: Bool

    public init(name: String, passed: Bool, detail: String, tested: Bool = true) {
        self.name = name
        self.passed = passed
        self.detail = detail
        self.tested = tested
    }

    public var status: String {
        tested ? (passed ? "pass" : "fail") : "not-tested"
    }
}

public struct BrewMDMDoctorCLI: Sendable {
    private let client: any BrewMDMDaemonStatusRequesting
    private let isExecutable: @Sendable (String) -> Bool
    private let now: @Sendable () -> UInt64
    private let json: Bool

    public init(
        client: any BrewMDMDaemonStatusRequesting,
        json: Bool = false,
        now: @escaping @Sendable () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970)) },
        isExecutable: @escaping @Sendable (String) -> Bool = {
            FileManager.default.isExecutableFile(atPath: $0)
        }
    ) {
        self.client = client
        self.json = json
        self.now = now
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
            ].contains(where: isExecutable),
            now: now()
        )
        let exitStatus = checks.allSatisfy { !$0.tested || $0.passed } ? EXIT_SUCCESS : EXIT_FAILURE
        return BrewMDMEnrollmentStatusCLIResult(
            standardOutput: json ? Self.jsonOutput(checks, snapshot: snapshot, now: now()) : Self.humanOutput(checks),
            exitStatus: exitStatus
        )
    }

    static func humanOutput(_ checks: [BrewMDMDoctorCheck]) -> String {
        checks.map {
            let label = $0.tested ? ($0.passed ? "PASS" : "FAIL") : "NOTE"
            return "\(label) \($0.name): \($0.detail)"
        }.joined(separator: "\n") + "\n"
    }

    static func jsonOutput(
        _ checks: [BrewMDMDoctorCheck],
        snapshot: BrewMDMDaemonStatusSnapshot?,
        now: UInt64
    ) -> String {
        var lastCheckIn: Any = NSNull()
        if let at = snapshot?.lastCheckInAt {
            lastCheckIn = ["at": at, "ageSeconds": now > at ? now - at : 0]
        }
        let object: [String: Any] = [
            "checks": checks.map { ["name": $0.name, "status": $0.status, "detail": $0.detail] },
            "lastCheckIn": lastCheckIn,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8)
        else { return "{}\n" }
        return text + "\n"
    }

    static func age(of seconds: UInt64) -> String {
        switch seconds {
        case ..<60: "\(seconds)s"
        case ..<3_600: "\(seconds / 60)m"
        case ..<86_400: "\(seconds / 3_600)h"
        default: "\(seconds / 86_400)d"
        }
    }

    public static func checks(
        snapshot: BrewMDMDaemonStatusSnapshot?,
        containmentLaunchable: Bool,
        pathShimIntact: Bool,
        homebrewReachable: Bool,
        now: UInt64
    ) -> [BrewMDMDoctorCheck] {
        // The doctor runs as the invoking user and has no authenticated path to
        // the control plane, so it cannot probe current reachability. The
        // daemon's last successful check-in is reported as exactly that.
        let checkIn: BrewMDMDoctorCheck
        if let at = snapshot?.lastCheckInAt {
            checkIn = .init(
                name: "last-successful-check-in", passed: true,
                detail: "at \(at) (unix seconds), \(age(of: now > at ? now - at : 0)) ago"
            )
        } else {
            checkIn = .init(
                name: "last-successful-check-in", passed: false,
                detail: "no successful check-in is reported"
            )
        }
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
            checkIn,
            .init(name: "control-plane-reachability", passed: false,
                  detail: "not tested: doctor does not contact the control plane; the check-in above may be old",
                  tested: false),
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
