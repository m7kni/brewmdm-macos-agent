import BrewMDMXPC
import Darwin

public enum BrewMDMCLILaunchError: Error, Equatable, Sendable {
    case unexpectedSelfIdentifier
}

public struct BrewMDMCLILaunchConfiguration: Sendable {
    public let machServiceName: BrewMDMDaemonStatusMachServiceName
    public let daemonIdentity: BrewMDMCodeSigningIdentity

    public static func make(signingInfo: any BrewMDMSelfSigningInfoProviding) throws -> Self {
        let selfIdentity = try signingInfo.selfSigningInfo()
        guard selfIdentity.bundleIdentifier == BrewMDMExecutableContract.cliBundleIdentifier else {
            throw BrewMDMCLILaunchError.unexpectedSelfIdentifier
        }
        return try Self(
            machServiceName: BrewMDMDaemonStatusMachServiceName(
                BrewMDMDaemonStatusContract.machServiceName
            ),
            daemonIdentity: BrewMDMCodeSigningIdentity(
                teamIdentifier: selfIdentity.teamIdentifier,
                bundleIdentifier: BrewMDMExecutableContract.daemonBundleIdentifier
            )
        )
    }
}

enum BrewMDMCLIExecutable {
    static func run(
        arguments: [String],
        signingInfo: any BrewMDMSelfSigningInfoProviding,
        clientFactory: @Sendable (BrewMDMCLILaunchConfiguration) ->
            any BrewMDMDaemonStatusRequesting = { configuration in
                BrewMDMDaemonStatusClient(
                    machServiceName: configuration.machServiceName,
                    daemonIdentity: configuration.daemonIdentity
                )
            }
    ) async -> BrewMDMEnrollmentStatusCLIResult {
        guard let command = try? BrewMDMCLICommand.parse(arguments: arguments) else {
            return BrewMDMEnrollmentStatusCLIResult(
                standardOutput: "invalid invocation\n",
                exitStatus: EXIT_FAILURE
            )
        }
        do {
            let configuration = try BrewMDMCLILaunchConfiguration.make(signingInfo: signingInfo)
            let client = clientFactory(configuration)
            switch command {
            case .status:
                return await BrewMDMEnrollmentStatusCLI(client: client).run()
            case .doctor:
                return await BrewMDMDoctorCLI(client: client).run()
            case .doctorJSON:
                return await BrewMDMDoctorCLI(client: client, json: true).run()
            case .exportDiagnostics:
                return await BrewMDMDiagnosticsBundleCLI(client: client).run()
            }
        } catch {
            return BrewMDMEnrollmentStatusCLIResult(
                standardOutput: "unavailable\n",
                exitStatus: EXIT_FAILURE
            )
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
