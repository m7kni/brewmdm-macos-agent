import Accessibility
import BrewMDMXPC
import SwiftUI

@main
struct BrewMDMApp: App {
  static let mainWindowID = "brewmdm-main-window"
  static let firstRunWindowID = "brewmdm-first-run"

  private let firstRunLaunchPolicy: BrewMDMFirstRunLaunchPolicy
  private let relaunch: BrewMDMAppRelaunch?

  @StateObject private var status: BrewMDMStatusViewModel
  @State private var startedRelaunchMonitor = false

  init() {
    let launchPolicy = BrewMDMFirstRunLaunchPolicy()
    let bundle = Bundle.main
    let version = bundle.object(forInfoDictionaryKey: BrewMDMAppRelaunchPolicy.bundleVersionKey) as? String
    // Capture our own version and signing identity before the installer can replace the bundle.
    let configuration = try? BrewMDMAppLaunchConfiguration.make(signingInfo: BrewMDMSecuritySelfSigningInfoProvider())
    firstRunLaunchPolicy = launchPolicy
    if let version, let configuration {
      relaunch = BrewMDMAppRelaunch(
        bundleURL: bundle.bundleURL, identity: configuration.appIdentity,
        policy: BrewMDMAppRelaunchPolicy(runningVersion: version, expectedVersion: launchPolicy.expectedRelaunchVersion)
      )
    } else {
      relaunch = nil
    }
    _status = StateObject(wrappedValue: BrewMDMStatusViewModel(
      client: Self.statusClient(configuration),
      notifications: BrewMDMUserNotificationDelivery(),
      postResultAnnouncement: { AccessibilityNotification.Announcement($0).post() },
      installedAgentVersion: { version }
    ))
  }

  var body: some Scene {
    MenuBarExtra {
      BrewMDMStatusView(viewModel: status)
    } label: {
      Group {
        if status.isRelaunchWaitingForText {
          Image(systemName: "arrow.clockwise.circle.fill")
            .accessibilityLabel("BrewMDM update ready to finish")
        } else if let word = status.menuBarPresentation.word {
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
      .task { await status.notices.run() }
      .onAppear {
        guard !startedRelaunchMonitor, let relaunch else { return }
        startedRelaunchMonitor = true
        // Keep this task alive across menu bar label changes and until the app quits.
        Task { await relaunch.run(status: status) }
      }
    }
    .menuBarExtraStyle(.window)

    Window("BrewMDM", id: Self.mainWindowID) {
      BrewMDMMainView(viewModel: status)
    }
    .defaultLaunchBehavior(.suppressed)
    .restorationBehavior(restorationBehavior)
    .defaultSize(width: 940, height: 640)
    .windowToolbarStyle(.unified)

    Window("Welcome to BrewMDM", id: Self.firstRunWindowID) {
      BrewMDMFirstRunView(status: status, launchPolicy: firstRunLaunchPolicy)
    }
    .defaultLaunchBehavior(firstRunLaunchPolicy.shouldPresent ? .presented : .suppressed)
    .restorationBehavior(restorationBehavior)
    .defaultSize(width: 620, height: 520)
  }

  private var restorationBehavior: SceneRestorationBehavior {
    firstRunLaunchPolicy.expectedRelaunchVersion == nil ? .automatic : .disabled
  }

  private static func statusClient(_ configuration: BrewMDMAppLaunchConfiguration?) -> any BrewMDMDaemonStatusRequesting {
    guard let configuration else { return BrewMDMUnavailableStatusClient() }
    return BrewMDMDaemonStatusClient(
      machServiceName: configuration.machServiceName,
      daemonIdentity: configuration.daemonIdentity
    )
  }
}
