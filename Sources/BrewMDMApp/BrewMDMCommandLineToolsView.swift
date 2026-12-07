import BrewMDMXPC
import SwiftUI

struct BrewMDMCommandLineToolsView: View {
  @State private var check = 0
  @State private var isChecking = false
  @State private var observation: BrewMDMCommandLineToolsStatus?

  var body: some View {
    GroupBox("Command Line Tools") {
      VStack(alignment: .leading, spacing: 8) {
        if isChecking {
          ProgressView("Checking this Mac…")
        } else if let observation {
          LabeledContent("Status", value: status(for: observation.state))
          if let path = observation.path {
            LabeledContent("Version", value: observation.version ?? "Unknown")
            LabeledContent("Path", value: path)
          }
          if observation.state == .notInstalled {
            Text("Ask your administrator to deploy Apple’s signed Command Line Tools package for this macOS version. Homebrew may need the tools to build software from source.")
              .foregroundStyle(.secondary)
          } else if observation.state == .incomplete {
            Text("""
              Some standalone tools are present, but not all the tools Homebrew checks for. \
              Ask your administrator to check the installation and deploy Apple’s signed package \
              for this macOS version if needed.
              """)
              .foregroundStyle(.secondary)
          } else if observation.state == .undetermined {
            Text("The daemon could not inspect the tools. Check again before asking your administrator to investigate.")
              .foregroundStyle(.secondary)
          }
        } else if check != 0 {
          Text("The daemon did not report Command Line Tools status. Check again.")
            .foregroundStyle(.secondary)
        }
        Button(check == 0 ? "Check this Mac" : "Check again") {
          isChecking = true
          check += 1
        }
        .disabled(isChecking)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .fixedSize(horizontal: false, vertical: true)
    }
    .task(id: check) {
      guard check != 0, isChecking else { return }
      let result = await Self.checkThisMac()
      guard !Task.isCancelled else { return }
      observation = result
      isChecking = false
    }
  }

  private static func checkThisMac() async -> BrewMDMCommandLineToolsStatus? {
    guard let configuration = try? BrewMDMAppLaunchConfiguration.make(
      signingInfo: BrewMDMSecuritySelfSigningInfoProvider()
    ) else { return nil }
    let client = BrewMDMDaemonStatusClient(
      machServiceName: configuration.machServiceName,
      daemonIdentity: configuration.daemonIdentity
    )
    return try? await client.commandLineTools()
  }

  private func status(for state: BrewMDMCommandLineToolsStatus.State) -> String {
    switch state {
    case .installed: "Installed"
    case .notInstalled: "Not installed"
    case .incomplete: "Incomplete"
    case .undetermined: "Undetermined"
    }
  }
}
