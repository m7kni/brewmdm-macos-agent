import AppKit
import BrewMDMProtocol
import BrewMDMXPC
import SwiftUI

struct BrewMDMStatusView: View {
  @ObservedObject var viewModel: BrewMDMStatusViewModel
  @Environment(\.openURL) private var openURL
  @State private var catalogueSearch = ""
  /// `MenuBarExtra(.window)` sizes its window to the content's ideal size, and a `ScrollView` has
  /// no intrinsic ideal height. Without an explicit frame the popover collapses to a few points
  /// tall: every section is present and scrollable, but nothing is reachable. These are
  /// presentation dimensions for one window, not protocol bounds, so they are not read from a
  /// limits file.
  /// Sized against the rendered content on the lab display: status, enrolment, catalogue and
  /// operations all visible at once without trailing dead space. macOS clamps a menu bar popover
  /// to the available screen height, so a shorter display scrolls rather than clips.
  private static let popoverWidth: CGFloat = 420
  private static let popoverHeight: CGFloat = 900

  @State private var pendingInstall: CatalogueEntryV1?
  @State private var requestKind = CataloguePackageKindV1.formula
  @State private var requestIdentity = ""
  @State private var requestJustification = ""

  var body: some View {
    ScrollView {
      VStack(alignment: .leading) {
        header
        Divider()
        statusSection
        enrollmentSection
        catalogueSection
        operationsSection
        Divider()
        footer
      }
      .padding()
    }
    .frame(width: Self.popoverWidth, height: Self.popoverHeight)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("brewmdm-companion")
    .confirmationDialog(
      "Request this install?",
      isPresented: Binding(
        get: { pendingInstall != nil },
        set: { if !$0 { pendingInstall = nil } }
      ),
      presenting: pendingInstall
    ) { entry in
      Button("Request install") {
        pendingInstall = nil
        Task { await viewModel.install(entry) }
      }
      Button("Cancel", role: .cancel) { pendingInstall = nil }
    } message: { entry in
      Text(
        "The daemon will ask the server to authorise a normal operation for \(entry.displayName). The app will not install it locally."
      )
    }
  }

  private var header: some View {
    HStack {
      Label("BrewMDM", systemImage: viewModel.menuBarSystemImage)
        .font(.headline)
      Spacer()
      Text(viewModel.statusLabel)
        .font(.caption)
        .foregroundStyle(.secondary)
    }
  }

  private var statusSection: some View {
    GroupBox("Status") {
      VStack(alignment: .leading) {
        LabeledContent(
          "Daemon",
          value: viewModel.isDaemonReachable
            ? "Reachable"
            : "Unavailable")
        LabeledContent("Last check-in", value: lastCheckInText)
        LabeledContent("Compliance", value: complianceText)
        if case .needsAttention(reason: nil) = viewModel.compliancePresentation {
          Text("The daemon did not supply a compliance reason.")
            .foregroundStyle(.secondary)
        }
        if viewModel.daemonConnection == .disconnected {
          Label(
            "Disconnected from the local daemon. Status, operation history, and catalogue actions are unavailable.",
            systemImage: "bolt.slash"
          )
          .foregroundStyle(.secondary)
        }
      }
      .accessibilityIdentifier("brewmdm-status")
    }
  }

  private var catalogueSection: some View {
    GroupBox("Self-service catalogue") {
      VStack(alignment: .leading) {
        switch viewModel.cataloguePresentation {
        case .loading:
          ProgressView("Loading authorised catalogue…")
        case .available(let entries, let requests):
          TextField("Search permitted software", text: $catalogueSearch)
          if filteredEntries(entries).isEmpty {
            Text("No permitted, uninstalled formula matches this search.")
              .foregroundStyle(.secondary)
          } else {
            ForEach(filteredEntries(entries), id: \.identity) { entry in
              catalogueEntry(entry)
            }
          }
          Divider()
          requestForm
          requestOutcomes(requests)
        case .unavailable(let reason):
          Text(reason)
          Text(
            "Formula installation and package requests cannot be started until the daemon supplies an authorised catalogue."
          )
          .foregroundStyle(.secondary)
        }
        LabeledContent("Cask install", value: "Unavailable")
        Text("Cask install and upgrade remain fail-closed in the companion app.")
          .foregroundStyle(.secondary)
        if let message = viewModel.catalogueActionMessage {
          Text(message)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("brewmdm-catalogue-action-status")
        }
      }
    }
  }

  private func catalogueEntry(_ entry: CatalogueEntryV1) -> some View {
    VStack(alignment: .leading) {
      HStack {
        Text(entry.displayName)
          .font(.subheadline)
        if entry.required {
          Text("Required")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
      Text(entry.identity)
        .font(.caption)
        .textSelection(.enabled)
      if let description = entry.description {
        Text(description)
          .foregroundStyle(.secondary)
      }
      if entry.selfInstallable, entry.kind == .formula {
        Button("Install") { pendingInstall = entry }
          .disabled(viewModel.isCatalogueActionRunning)
      } else {
        Text(entry.selfInstallUnavailableReason ?? "Self-install unavailable.")
          .foregroundStyle(.secondary)
      }
    }
    .padding(.vertical, 2)
  }

  private var requestForm: some View {
    VStack(alignment: .leading) {
      Text("Request other software")
        .font(.subheadline)
      Picker("Package kind", selection: $requestKind) {
        Text("Formula").tag(CataloguePackageKindV1.formula)
        Text("Cask").tag(CataloguePackageKindV1.cask)
      }
      .pickerStyle(.segmented)
      TextField("Tap/package identity", text: $requestIdentity)
      TextField("Why you need it", text: $requestJustification, axis: .vertical)
        .lineLimit(2...4)
      Text("Justification limit: \(CatalogueLimitsV1.justificationUtf8BytesMaximum) UTF-8 bytes.")
        .font(.caption)
        .foregroundStyle(.secondary)
      Button("Submit request") {
        let kind = requestKind
        let identity = requestIdentity
        let justification = requestJustification
        Task {
          await viewModel.requestCatalogueItem(
            kind: kind,
            identity: identity,
            justification: justification
          )
        }
      }
      .disabled(
        viewModel.isCatalogueActionRunning
          || requestIdentity.isEmpty
          || requestJustification.isEmpty
          || UInt64(requestJustification.utf8.count)
            > CatalogueLimitsV1.justificationUtf8BytesMaximum
      )
    }
  }

  @ViewBuilder
  private func requestOutcomes(_ requests: [CatalogueRequestV1]) -> some View {
    if !requests.isEmpty {
      Divider()
      Text("Your requests")
        .font(.subheadline)
      ForEach(requests, id: \.requestId) { request in
        VStack(alignment: .leading) {
          Text(request.identity)
            .font(.caption)
          LabeledContent("State", value: request.state.rawValue.capitalized)
          if let reason = request.rejectionReason {
            Text(reason)
              .foregroundStyle(.secondary)
          }
        }
      }
    }
  }

  private func filteredEntries(_ entries: [CatalogueEntryV1]) -> [CatalogueEntryV1] {
    let query = catalogueSearch.trimmingCharacters(in: .whitespacesAndNewlines)
      .localizedLowercase
    guard !query.isEmpty else { return entries }
    return entries.filter {
      $0.displayName.localizedLowercase.contains(query)
        || $0.identity.localizedLowercase.contains(query)
        || ($0.description?.localizedLowercase.contains(query) ?? false)
    }
  }

  private var enrollmentSection: some View {
    GroupBox("Enrollment") {
      VStack(alignment: .leading) {
        Text(enrollmentSummary)
        if case .awaitingApproval(let presentation) = viewModel.status {
          if presentation.locatorRotated {
            Label(
              "Enrollment code rotated. The previous code is invalid.",
              systemImage: "arrow.trianglehead.2.clockwise.rotate.90"
            )
            .foregroundStyle(.secondary)
          }
          LabeledContent("Enrollment code") {
            Text(presentation.locatorCode)
              .monospaced()
              .textSelection(.enabled)
          }
          LabeledContent("Expires", value: formattedDate(presentation.expiresAt))
          HStack {
            Button("Copy code") {
              NSPasteboard.general.clearContents()
              NSPasteboard.general.setString(
                presentation.locatorCode,
                forType: .string
              )
            }
            if let verificationURL = presentation.verificationURL {
              Button("Open approval page") {
                openURL(verificationURL)
              }
            }
          }
        }
      }
    }
  }

  private var operationsSection: some View {
    GroupBox("This Mac’s operations") {
      VStack(alignment: .leading) {
        if viewModel.daemonConnection == .disconnected {
          Text("Operation history is unavailable while the daemon is disconnected.")
            .foregroundStyle(.secondary)
        } else if let active = viewModel.activeOperation {
          operationView(active, heading: "In progress")
        } else {
          Text("No operation is currently in progress.")
            .foregroundStyle(.secondary)
        }
        Divider()
        if viewModel.completedOperations.isEmpty {
          Text("Completed operations will appear here after the daemon reports one.")
            .foregroundStyle(.secondary)
        } else {
          ForEach(viewModel.completedOperations, id: \.operationID) { operation in
            operationView(operation, heading: "Completed")
          }
        }
      }
    }
  }

  private var footer: some View {
    HStack {
      Button(viewModel.isRefreshing ? "Refreshing…" : "Refresh") {
        Task { await viewModel.refresh() }
      }
      .disabled(viewModel.isRefreshing)
      Spacer()
      Button("Quit BrewMDM") {
        NSApp.terminate(nil)
      }
    }
  }

  private func operationView(
    _ operation: BrewMDMDaemonOperationSummary,
    heading: String
  ) -> some View {
    VStack(alignment: .leading) {
      Text(heading)
        .font(.subheadline)
      Text(operationDescription(operation))
      Text(operation.targetIdentity)
        .font(.caption)
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
      LabeledContent("Disposition", value: operationStateText(operation.state))
      if let finishedAt = operation.finishedAt {
        LabeledContent("Finished", value: formattedDate(finishedAt))
      }
    }
    .accessibilityElement(children: .contain)
  }

  private var lastCheckInText: String {
    guard let timestamp = viewModel.snapshot?.lastCheckInAt else {
      return viewModel.isDaemonReachable ? "Not yet recorded" : "Unknown"
    }
    return formattedDate(timestamp)
  }

  private var complianceText: String {
    switch viewModel.compliancePresentation {
    case .unavailable:
      return "Unknown"
    case .notEvaluated:
      return "Not evaluated"
    case .compliant:
      return "Compliant"
    case .needsAttention:
      return "Needs attention"
    }
  }

  private var enrollmentSummary: String {
    switch viewModel.status {
    case .starting:
      return "Enrollment is starting."
    case .awaitingApproval:
      return "Approval is required to finish enrollment."
    case .enrolled:
      return "This Mac is enrolled."
    case .notConverging(let reason):
      switch reason {
      case .policyTrustUnavailable:
        return "This Mac is enrolled but policy trust is not converging. Contact your administrator."
      case .policyAuthorityChanged:
        return "This Mac is enrolled under a different control-plane authority. Re-enroll this Mac."
      case .inventoryPublicationUnavailable:
        return "This Mac is enrolled but inventory publication is blocked. Contact your administrator."
      }
    case .failedClosed:
      return "Enrollment is blocked. Contact your administrator."
    case .unavailable:
      return "Enrollment status is unavailable while the daemon cannot be reached."
    }
  }

  private func operationDescription(_ operation: BrewMDMDaemonOperationSummary) -> String {
    let action: String
    switch operation.operation {
    case .install:
      action = "Install"
    case .upgrade:
      action = "Upgrade"
    case .uninstall:
      action = "Uninstall"
    }
    let kind = operation.targetKind == .formula ? "formula" : "cask"
    return "\(action) \(kind)"
  }

  private func operationStateText(_ state: BrewMDMDaemonOperationState) -> String {
    switch state {
    case .offered:
      return "Preparing"
    case .running:
      return "Running"
    case .succeeded:
      return "Succeeded"
    case .failed:
      return "Failed"
    case .cancelled:
      return "Cancelled"
    case .expired:
      return "Expired"
    case .denied:
      return "Denied by policy"
    }
  }

  private func formattedDate(_ timestamp: UInt64) -> String {
    Date(timeIntervalSince1970: TimeInterval(timestamp)).formatted(
      date: .abbreviated,
      time: .standard
    )
  }
}
