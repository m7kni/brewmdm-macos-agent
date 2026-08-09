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
      Group {
        if let word = status.menuBarPresentation.word {
          Label {
            Text(word)
          } icon: {
            Image(systemName: status.menuBarPresentation.symbol)
              .symbolRenderingMode(.monochrome)
          }
          .accessibilityLabel("BrewMDM, \(word)")
        } else {
          Image(systemName: status.menuBarPresentation.symbol)
            .symbolRenderingMode(.monochrome)
            .accessibilityLabel("BrewMDM, \(status.statusLabel)")
        }
      }
      .task { await status.run() }
    }
    .menuBarExtraStyle(.window)

    Window("BrewMDM", id: Self.mainWindowID) {
      BrewMDMMainView(viewModel: status)
    }
    .defaultLaunchBehavior(.suppressed)
    .defaultSize(width: 940, height: 640)
    .windowToolbarStyle(.unified)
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
