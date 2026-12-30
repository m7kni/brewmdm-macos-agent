import BrewMDMXPC
import SwiftUI

/// The companion owns this check, so leaving Diagnostics does not restart or lose a requested result.
@MainActor
final class BrewMDMCommandLineToolsModel: ObservableObject {
  enum Presentation: Equatable {
    case idle
    case checking
    case finished(BrewMDMCommandLineToolsStatus?)
  }

  static let unavailableText = "The daemon did not report Command Line Tools status. Check again."
  static let inspectionFailureText = "The daemon could not inspect the tools. Check again before asking your administrator to investigate."

  @Published private(set) var presentation = Presentation.idle
  private let read: @MainActor () async -> BrewMDMCommandLineToolsStatus?
  private let postResultAnnouncement: BrewMDMResultAnnouncementPoster

  init(
    read: @escaping @MainActor () async -> BrewMDMCommandLineToolsStatus?,
    postResultAnnouncement: @escaping BrewMDMResultAnnouncementPoster
  ) {
    self.read = read
    self.postResultAnnouncement = postResultAnnouncement
  }

  func check() async {
    guard presentation != .checking else { return }
    presentation = .checking
    let observation = await read()
    presentation = .finished(observation)
    let announcement = observation.map {
      $0.state == .undetermined ? Self.inspectionFailureText : "Command Line Tools status: \(Self.status(for: $0.state))."
    }
    postResultAnnouncement(announcement ?? Self.unavailableText)
  }

  static func status(for state: BrewMDMCommandLineToolsStatus.State) -> String {
    switch state {
    case .installed: "Installed"
    case .notInstalled: "Not installed"
    case .incomplete: "Incomplete"
    case .undetermined: "Undetermined"
    }
  }
}

struct BrewMDMCommandLineToolsView: View {
  @ObservedObject var model: BrewMDMCommandLineToolsModel

  var body: some View {
    GroupBox("Command Line Tools") {
      VStack(alignment: .leading, spacing: 8) {
        switch model.presentation {
        case .idle:
          EmptyView()
        case .checking:
          ProgressView("Checking this Mac…")
        case .finished(let observation):
          if let observation {
            resultContent(observation)
          } else {
            Text(BrewMDMCommandLineToolsModel.unavailableText)
              .foregroundStyle(.secondary)
          }
        }
        Button(model.presentation == .idle ? "Check this Mac" : "Check again") {
          Task { await model.check() }
        }
        .disabled(model.presentation == .checking)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .fixedSize(horizontal: false, vertical: true)
    }
  }

  @ViewBuilder
  private func resultContent(_ observation: BrewMDMCommandLineToolsStatus) -> some View {
    LabeledContent("Status", value: BrewMDMCommandLineToolsModel.status(for: observation.state))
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
      Text(BrewMDMCommandLineToolsModel.inspectionFailureText)
        .foregroundStyle(.secondary)
    }
  }
}
