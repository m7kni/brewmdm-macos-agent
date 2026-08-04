import BrewMDMXPC
import Darwin

public enum BrewMDMCLILaunchError: Error, Equatable, Sendable {
    case unexpectedSelfIdentifier
}

public struct BrewMDMCLILaunchConfiguration: Sendable {
    public let machServiceName: BrewMDMRootHelperMachServiceName
    public let rootHelperIdentity: BrewMDMCodeSigningIdentity

    public static func make(signingInfo: any BrewMDMSelfSigningInfoProviding) throws -> Self {
        let selfIdentity = try signingInfo.selfSigningInfo()
        guard selfIdentity.bundleIdentifier == BrewMDMExecutableContract.cliBundleIdentifier else {
            throw BrewMDMCLILaunchError.unexpectedSelfIdentifier
        }
        return try Self(
            machServiceName: BrewMDMRootHelperMachServiceName(BrewMDMExecutableContract.machServiceName),
            rootHelperIdentity: BrewMDMCodeSigningIdentity(
                teamIdentifier: selfIdentity.teamIdentifier,
                bundleIdentifier: BrewMDMExecutableContract.rootHelperBundleIdentifier
            )
        )
    }
}

public enum BrewMDMCLIProcessResult: Equatable, Sendable {
    case available
    case denied
    case unavailable
    case invalidInvocation

    public var standardOutput: String {
        switch self {
        case .available: "available\n"
        case .denied: "denied\n"
        case .unavailable: "unavailable\n"
        case .invalidInvocation: "invalid invocation\n"
        }
    }

    public var exitStatus: Int32 {
        switch self {
        case .available: EXIT_SUCCESS
        case .denied, .unavailable, .invalidInvocation: EXIT_FAILURE
        }
    }
}

enum BrewMDMCLIExecutable {
    static func run(
        arguments: [String],
        signingInfo: any BrewMDMSelfSigningInfoProviding
    ) async -> BrewMDMCLIProcessResult {
        guard (try? BrewMDMCLICommand.parse(arguments: arguments)) == .status else {
            return .invalidInvocation
        }
        do {
            let configuration = try BrewMDMCLILaunchConfiguration.make(signingInfo: signingInfo)
            let client = BrewMDMRootHelperClient(
                machServiceName: configuration.machServiceName,
                rootHelperIdentity: configuration.rootHelperIdentity
            )
            switch await BrewMDMCLI(client: client).run(arguments: arguments) {
            case .available: return .available
            case .denied: return .denied
            case .unavailable, .invalidInvocation: return .unavailable
            }
        } catch {
            return .unavailable
        }
    }
}

@main
enum BrewMDMCLIMain {
    static func main() async {
        let result = await BrewMDMCLIExecutable.run(
            arguments: Array(CommandLine.arguments.dropFirst()),
            signingInfo: BrewMDMSecuritySelfSigningInfoProvider()
        )
        print(result.standardOutput, terminator: "")
        exit(result.exitStatus)
    }
}
