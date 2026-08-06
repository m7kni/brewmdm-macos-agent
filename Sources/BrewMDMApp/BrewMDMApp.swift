import BrewMDMXPC
import SwiftUI

@main
struct BrewMDMApp: App {
    @StateObject private var status = BrewMDMStatusViewModel(
        client: BrewMDMApp.defaultStatusClient()
    )

    var body: some Scene {
        WindowGroup("BrewMDM") {
            BrewMDMStatusView(viewModel: status)
                .task {
                    await status.refresh()
                }
        }
    }

    private static func defaultStatusClient() -> any BrewMDMDaemonStatusRequesting {
        guard let configuration = try? BrewMDMAppLaunchConfiguration.make(
            signingInfo: BrewMDMSecuritySelfSigningInfoProvider()
        ) else {
            return BrewMDMUnavailableStatusClient()
        }
        return BrewMDMDaemonStatusClient(
            machServiceName: configuration.machServiceName,
            daemonIdentity: configuration.daemonIdentity
        )
    }
}
