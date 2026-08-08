import BrewMDMBuild
import BrewMDMXPC
import Darwin

public enum BrewMDMCLICommand: Equatable, Sendable {
    case status

    public static func parse(arguments: [String]) throws -> Self {
        guard arguments == ["status"] else {
            throw BrewMDMCLIError.invalidInvocation
        }
        return .status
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
