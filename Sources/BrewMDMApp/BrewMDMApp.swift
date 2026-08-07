import BrewMDMXPC
import SwiftUI

@main
struct BrewMDMApp: App {
  static let mainWindowID = "brewmdm-main-window"

  @StateObject private var status = BrewMDMStatusViewModel(
    client: BrewMDMApp.defaultStatusClient(),
    notifications: BrewMDMUserNotificationDelivery()
  )

  var body: some Scene {
    MenuBarExtra {
      BrewMDMStatusView(viewModel: status)
    } label: {
      Label("BrewMDM", systemImage: status.menuBarSystemImage)
        .task {
          await status.run()
        }
    }
    .menuBarExtraStyle(.window)

    Window("BrewMDM", id: Self.mainWindowID) {
      BrewMDMMainView(viewModel: status)
    }
    .defaultLaunchBehavior(.suppressed)
    .defaultSize(width: 760, height: 720)
  }

  private static func defaultStatusClient() -> any BrewMDMDaemonStatusRequesting {
    guard
      let configuration = try? BrewMDMAppLaunchConfiguration.make(
        signingInfo: BrewMDMSecuritySelfSigningInfoProvider()
      )
    else {
      return BrewMDMUnavailableStatusClient()
    }
    return BrewMDMDaemonStatusClient(
      machServiceName: configuration.machServiceName,
      daemonIdentity: configuration.daemonIdentity
    )
  }
}
