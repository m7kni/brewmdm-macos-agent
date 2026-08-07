import SwiftUI

struct BrewMDMStatusView: View {
  @ObservedObject var viewModel: BrewMDMStatusViewModel
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    VStack(alignment: .leading) {
      HStack {
        Label("BrewMDM", systemImage: viewModel.menuBarSystemImage)
          .font(.headline)
        Spacer()
        Text(viewModel.statusLabel)
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      Divider()

      LabeledContent(
        "Daemon",
        value: viewModel.isDaemonReachable ? "Reachable" : "Unavailable"
      )
      LabeledContent("Enrollment", value: enrollmentState)
      LabeledContent("Compliance", value: complianceText)
      LabeledContent("Last check-in", value: lastCheckInText)

      if let blockingMessage {
        Label(blockingMessage, systemImage: "exclamationmark.triangle.fill")
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("brewmdm-current-blocking-reason")
      }

      Divider()

      Button {
        openWindow(id: BrewMDMApp.mainWindowID)
      } label: {
        Label("Open BrewMDM", systemImage: "macwindow")
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
      .accessibilityIdentifier("brewmdm-open-main-window")

      Button(viewModel.isRefreshing ? "Refreshing…" : "Refresh status") {
        Task { await viewModel.refresh() }
      }
      .disabled(viewModel.isRefreshing)
    }
    .padding()
    .frame(width: 340)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("brewmdm-status-popover")
  }

  private var enrollmentState: String {
    switch viewModel.status {
    case .starting:
      "Starting"
    case .awaitingApproval:
      "Approval needed"
    case .enrolled, .notConverging:
      "Enrolled"
    case .failedClosed:
      "Blocked"
    case .unavailable:
      "Unknown"
    }
  }

  private var complianceText: String {
    switch viewModel.compliancePresentation {
    case .unavailable:
      "Unknown"
    case .notEvaluated:
      "Not evaluated"
    case .compliant:
      "Compliant"
    case .needsAttention:
      "Needs attention"
    }
  }

  private var lastCheckInText: String {
    guard let timestamp = viewModel.snapshot?.lastCheckInAt else {
      return viewModel.isDaemonReachable ? "Not yet recorded" : "Unknown"
    }
    return Date(timeIntervalSince1970: TimeInterval(timestamp)).formatted(
      date: .abbreviated,
      time: .standard
    )
  }

  private var blockingMessage: String? {
    if viewModel.daemonConnection == .disconnected {
      return "The companion cannot reach the local daemon."
    }
    switch viewModel.status {
    case .notConverging(.policyTrustUnavailable):
      return "Policy trust is not converging. Contact your administrator."
    case .notConverging(.policyAuthorityChanged):
      return "This Mac is enrolled under a different control-plane authority. Re-enroll this Mac."
    case .notConverging(.inventoryPublicationUnavailable):
      return "Inventory publication is blocked. Contact your administrator."
    case .failedClosed:
      return "Enrollment is blocked. Contact your administrator."
    case .starting, .awaitingApproval, .enrolled, .unavailable:
      return nil
    }
  }
}
