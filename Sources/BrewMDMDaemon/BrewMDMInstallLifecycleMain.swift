import BrewMDMDaemon
import BrewMDMHomebrewOwnership
import BrewMDMServiceLifecycle
import Darwin

@main
struct BrewMDMInstallLifecycleMain {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard let command = BrewMDMInstallLifecycleCommand.parse(arguments), geteuid() == 0 else {
            exit(EX_USAGE)
        }

        do {
            let serviceAccounts = try DarwinBrewMDMServiceAccountSystem()
            switch command {
            case .install:
                try BrewMDMInstallLifecycle(
                    serviceSystem: serviceAccounts,
                    ownershipSystem: DarwinHomebrewOwnershipMigrationSystem(),
                    stateStore: DarwinBrewMDMInstallStateStore()
                ).install()
            case .uninstall:
                try BrewMDMInstallLifecycle(
                    serviceSystem: serviceAccounts,
                    ownershipSystem: DarwinHomebrewOwnershipMigrationSystem(),
                    stateStore: DarwinBrewMDMInstallStateStore()
                ).uninstall()
            }
        } catch {
            exit(EX_SOFTWARE)
        }
    }
}
