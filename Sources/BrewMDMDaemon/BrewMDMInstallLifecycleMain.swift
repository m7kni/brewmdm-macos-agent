import BrewMDMBuild
import BrewMDMDaemon
import BrewMDMHomebrewOwnership
import BrewMDMServiceLifecycle
import Darwin
import Foundation
import OSLog

@main
struct BrewMDMInstallLifecycleMain {
    static func main() {
        let logger = Logger(
            subsystem: BrewMDMAgentBuild.variant.productIdentifierPrefix,
            category: "installer-lifecycle"
        )
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard let command = BrewMDMInstallLifecycleCommand.parse(arguments) else {
            let message = BrewMDMInstallLifecycleFailureLog.message(
                command: nil,
                stage: .admission
            )
            logger.error(
                "\(message, privacy: .public)"
            )
            FileHandle.standardError.write(Data((message + "\n").utf8))
            exit(EX_USAGE)
        }
        guard geteuid() == 0 else {
            let message = BrewMDMInstallLifecycleFailureLog.message(
                command: command,
                stage: .admission
            )
            logger.error(
                "\(message, privacy: .public)"
            )
            FileHandle.standardError.write(Data((message + "\n").utf8))
            exit(EX_USAGE)
        }

        let stages = BrewMDMInstallLifecycleStageRecorder(
            initialStage: .serviceAccountComposition
        )
        do {
            let serviceAccounts = try DarwinBrewMDMServiceAccountSystem()
            let lifecycle = BrewMDMInstallLifecycle(
                serviceSystem: serviceAccounts,
                ownershipSystem: DarwinHomebrewOwnershipMigrationSystem(),
                stateStore: DarwinBrewMDMInstallStateStore(),
                deviceIdentityKeyRemover: DarwinBrewMDMSystemKeychainDeviceIdentityKeyRemover(),
                endpointLogStatusArtifactRemover: DarwinBrewMDMEndpointLogStatusArtifactRemover(),
                commandPathShimFactory: {
                    BrewCommandPathShimLifecycle(
                        probe: DarwinBrewCommandPathShimProbe(),
                        files: try DarwinBrewCommandPathShimFileSystem(
                            allowMissingRuntimeIdentity: command == .uninstall
                        )
                    )
                },
                commandPathShimFailureRecorder: { message in
                    logger.error("\(message, privacy: .public)")
                },
                stageRecorder: stages
            )
            switch command {
            case .install:
                try lifecycle.install {
                    stages.record(.preauthorisationCustody)
                    try DarwinBrewMDMPreauthorisationHandoff().install()
                }
            case .uninstall:
                try lifecycle.uninstall {
                    stages.record(.preauthorisationCustody)
                    try DarwinBrewMDMPreauthorisationHandoff().uninstall()
                }
            case .prepareHomebrew:
                stages.record(.homebrewPreparation)
                try BrewMDMHomebrewPreparation(
                    serviceSystem: serviceAccounts,
                    stateStore: DarwinBrewMDMInstallStateStore()
                ).prepare()
            }
            let message = BrewMDMInstallLifecycleConsoleMessage.success(command: command)
            FileHandle.standardOutput.write(Data((message + "\n").utf8))
        } catch {
            let message = BrewMDMInstallLifecycleFailureLog.message(
                command: command,
                stage: stages.stage,
                error: error,
                rollbackError: (error as? BrewMDMInstallRollbackFailure)?.rollbackError
            )
            logger.error(
                "\(message, privacy: .public)"
            )
            FileHandle.standardError.write(Data((message + "\n").utf8))
            exit(EX_SOFTWARE)
        }
    }
}
