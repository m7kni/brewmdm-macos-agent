import BrewMDMBuild
import BrewMDMShellProbe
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
    static let expectedPathActivation = Data("/opt/brewmdm/bin\n/opt/homebrew/bin\n".utf8)
    private static let packagedLauncherPath = "/Library/Application Support/BrewMDM/brew-command-launcher"
    private static let activeLauncherPath = "/opt/brewmdm/bin/brew"
    private static let pathActivationPath = "/private/etc/paths.d/00-brewmdm"

    private let client: any BrewMDMDaemonStatusRequesting
    private let isExecutable: @Sendable (String) -> Bool
    private let pathActivationActive: @Sendable () -> Bool
    private let brewResolution: @Sendable () -> BrewMDMBrewResolution
    private let now: @Sendable () -> UInt64
    private let json: Bool

    public init(
        client: any BrewMDMDaemonStatusRequesting,
        json: Bool = false,
        now: @escaping @Sendable () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970)) },
        isExecutable: (@Sendable (String) -> Bool)? = nil,
        pathActivationActive: (@Sendable () -> Bool)? = nil,
        brewResolution: (@Sendable () -> BrewMDMBrewResolution)? = nil
    ) {
        self.client = client
        self.json = json
        self.now = now
        let injectedExecutable = isExecutable != nil
        let resolvedExecutable = isExecutable ?? {
            FileManager.default.isExecutableFile(atPath: $0)
        }
        self.isExecutable = resolvedExecutable
        self.pathActivationActive = pathActivationActive ?? {
            if injectedExecutable {
                return resolvedExecutable(Self.activeLauncherPath)
            }
            return Self.hasActivePathFile(at: Self.pathActivationPath)
        }
        // A test that injects the filesystem view gets a matching answer and
        // never starts the real login shell of the machine running it.
        self.brewResolution = brewResolution ?? {
            if injectedExecutable {
                return resolvedExecutable(Self.activeLauncherPath) ? .managed : .bypassed
            }
            return BrewMDMBrewResolutionProbe().resolve()
        }
    }

    static func hasActivePathFile(at path: String) -> Bool {
        let descriptor = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return false }
        defer { _ = Darwin.close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_size == off_t(expectedPathActivation.count)
        else { return false }
        var buffer = [UInt8](repeating: 0, count: expectedPathActivation.count + 1)
        var total = 0
        while total < buffer.count {
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(descriptor, base.advanced(by: total), raw.count - total)
            }
            if count < 0 {
                if errno == EINTR { continue }
                return false
            }
            if count == 0 { break }
            total += count
        }
        return total == expectedPathActivation.count
            && Data(buffer.prefix(total)) == expectedPathActivation
    }

    public func run() async -> BrewMDMEnrollmentStatusCLIResult {
        let snapshot = try? await client.status()
        let policyState = try? await (client as? any BrewMDMDaemonPolicyStateRequesting)?.policyState()
        let checks = Self.checks(
            snapshot: snapshot,
            policyState: policyState,
            containmentLaunchable: isExecutable(
                "/Library/Application Support/BrewMDM/BrewMDMContainment.app/Contents/MacOS/brewmdm-containment"
            ),
            pathShimIntact: isExecutable(Self.packagedLauncherPath)
                && isExecutable(Self.activeLauncherPath)
                && pathActivationActive(),
            homebrewReachable: [
                "/opt/homebrew/bin/brew",
                "/usr/local/bin/brew",
            ].contains(where: isExecutable),
            brewResolution: brewResolution(),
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

    /// "No policy assigned" passes: the Mac runs on the open default. A policy
    /// that could not be verified fails, because changes are refused.
    private static func policyCheck(
        trusted: Bool,
        state: BrewMDMDaemonPolicyState?
    ) -> BrewMDMDoctorCheck {
        let (passed, detail) = switch (trusted, state) {
        case (false, _): (false, "trusted policy is unavailable")
        case (true, .active): (true, "trusted policy is active")
        case (true, .notAssigned):
            (true, "no policy is assigned to this Mac, so no package policy restrictions apply")
        case (true, .unverified):
            (false, "the package policy could not be verified, so managed Homebrew changes are refused")
        case (true, nil): (true, "policy trust is established; the daemon did not report a policy state")
        }
        return .init(name: "policy-trust-state-present", passed: passed, detail: detail)
    }

    public static func checks(
        snapshot: BrewMDMDaemonStatusSnapshot?,
        policyState: BrewMDMDaemonPolicyState? = nil,
        containmentLaunchable: Bool,
        pathShimIntact: Bool,
        homebrewReachable: Bool,
        brewResolution: BrewMDMBrewResolution = .managed,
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
            || snapshot?.blockingReason == .reportDeliveryWaiting
        let policyTrust = enrolled
            && snapshot?.blockingReason != .policyTrustUnavailable
            && snapshot?.blockingReason != .policyAuthorityChanged
        return [
            .init(name: "daemon-running-and-enrolled", passed: enrolled,
                  detail: enrolled ? "daemon replied enrolled" : "daemon did not reply enrolled"),
            policyCheck(trusted: policyTrust, state: policyState),
            .init(name: "containment-executor-launchable", passed: containmentLaunchable,
                  detail: containmentLaunchable ? "fixed executable is launchable" : "fixed executable is unavailable"),
            .init(name: "path-shim-intact", passed: pathShimIntact,
                  detail: pathShimIntact
                      ? "active PATH shim is installed"
                      : "active PATH shim is missing or incomplete"),
            brewResolutionCheck(brewResolution),
            .init(name: "homebrew-reachable", passed: homebrewReachable,
                  detail: homebrewReachable ? "fixed Homebrew executable exists" : "Homebrew executable is unavailable"),
            checkIn,
            .init(name: "control-plane-reachability", passed: false,
                  detail: "not tested: doctor does not contact the control plane; the check-in above may be old",
                  tested: false),
        ]
    }

    /// The installed files cannot show the shell's lookup order, so this asks a
    /// fresh login shell. A bypass means local `brew` changes never reach
    /// BrewMDM, whatever the other checks say.
    static func brewResolutionCheck(_ resolution: BrewMDMBrewResolution) -> BrewMDMDoctorCheck {
        let name = "brew-resolves-to-managed-command"
        switch resolution {
        case .managed:
            return .init(name: name, passed: true, detail: "a fresh login shell runs the managed brew command")
        case .bypassed:
            return .init(
                name: name, passed: false,
                detail: "a fresh login shell does not run the managed brew command, so local brew changes bypass BrewMDM; "
                    + "check your shell profile for a brew alias, function or PATH change"
            )
        case .untested:
            return .init(
                name: name, passed: false,
                detail: "not tested: doctor could not read how your login shell resolves brew",
                tested: false
            )
        }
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

    private let now: @Sendable () -> Date

    public init(client: any BrewMDMDaemonStatusRequesting, now: @escaping @Sendable () -> Date = Date.init) {
        self.client = client
        self.now = now
    }

    public func run() async -> BrewMDMEnrollmentStatusCLIResult {
        do {
            return Self.present(try await client.status(), now: now())
        } catch {
            return BrewMDMEnrollmentStatusCLIResult(
                standardOutput: "build variant: \(BrewMDMAgentBuild.variant.rawValue)\nunavailable\n",
                exitStatus: EXIT_FAILURE
            )
        }
    }

    private static func present(
        _ snapshot: BrewMDMDaemonStatusSnapshot, now: Date
    ) -> BrewMDMEnrollmentStatusCLIResult {
        let variant = "build variant: \(snapshot.buildVariant.rawValue)\n"
        switch snapshot.state {
        case .starting:
            return BrewMDMEnrollmentStatusCLIResult(
                standardOutput: variant + "enrollment starting\n",
                exitStatus: EXIT_SUCCESS
            )
        case .notConfigured:
            return BrewMDMEnrollmentStatusCLIResult(
                standardOutput: variant + "enrollment not configured\n",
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
            let expiryDate = Date(timeIntervalSince1970: TimeInterval(expiry))
            guard expiryDate > now else {
                return BrewMDMEnrollmentStatusCLIResult(
                    standardOutput: variant + "Enrollment code expired. Run status again to check for a new code.\n",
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
                    + "Expires at: \(expiryDate.formatted(.iso8601))\n"
                    + "A daemon restart replaces this code. "
                    + "Do not approve a code shown by an earlier status check.\n",
                exitStatus: EXIT_SUCCESS
            )
        }
    }
}
