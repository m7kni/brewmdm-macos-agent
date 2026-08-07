import AppKit
import BrewMDMXPC
import SwiftUI

struct BrewMDMStatusView: View {
    @ObservedObject var viewModel: BrewMDMStatusViewModel
    @Environment(\.openURL) private var openURL

    var body: some View {
        ScrollView {
            VStack(alignment: .leading) {
                header
                Divider()
                statusSection
                enrollmentSection
                operationsSection
                Divider()
                footer
            }
            .padding()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("brewmdm-companion")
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
                LabeledContent("Daemon", value: viewModel.isDaemonReachable
                    ? "Reachable"
                    : "Unavailable")
                LabeledContent("Last check-in", value: lastCheckInText)
                LabeledContent("Compliance", value: complianceText)
            }
            .accessibilityIdentifier("brewmdm-status")
        }
    }

    private var enrollmentSection: some View {
        GroupBox("Enrollment") {
            VStack(alignment: .leading) {
                Text(enrollmentSummary)
                if case let .awaitingApproval(presentation) = viewModel.status {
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
                if let active = viewModel.snapshot?.activeOperation {
                    operationView(active, heading: "In progress")
                } else {
                    Text("No operation is currently in progress.")
                        .foregroundStyle(.secondary)
                }
                Divider()
                if let recent = viewModel.snapshot?.recentOperation {
                    operationView(recent, heading: "Most recent")
                } else {
                    Text("Completed operations will appear here after the daemon reports one.")
                        .foregroundStyle(.secondary)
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
        guard let compliance = viewModel.snapshot?.compliance else { return "Unknown" }
        switch compliance {
        case .notEvaluated:
            return "Not evaluated"
        case .compliant:
            return "Compliant"
        case .nonCompliant:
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
