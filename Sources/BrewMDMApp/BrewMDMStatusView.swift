import AppKit
import SwiftUI

struct BrewMDMStatusView: View {
    @ObservedObject var viewModel: BrewMDMStatusViewModel
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("BrewMDM")
                .font(.largeTitle)

            statusContent

            Button(viewModel.isRefreshing ? "Refreshing…" : "Refresh") {
                Task { await viewModel.refresh() }
            }
            .disabled(viewModel.isRefreshing)
        }
        .frame(minWidth: 420)
        .padding(24)
    }

    @ViewBuilder
    private var statusContent: some View {
        switch viewModel.status {
        case .starting:
            statusMessage("Enrollment is starting.")
        case .enrolled:
            statusMessage("This Mac is enrolled.")
        case .failedClosed:
            statusMessage("Enrollment is blocked. Contact your administrator.")
        case .unavailable:
            statusMessage("The BrewMDM daemon is unavailable.")
        case let .awaitingApproval(presentation):
            awaitingApprovalContent(presentation)
        }
    }

    private func statusMessage(_ message: String) -> some View {
        Text(message)
            .accessibilityIdentifier("brewmdm-status")
    }

    private func awaitingApprovalContent(
        _ presentation: BrewMDMEnrollmentPresentation
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Awaiting approval")
                .accessibilityIdentifier("brewmdm-status")
            if presentation.locatorRotated {
                Text("Enrollment code rotated. The previous code is invalid.")
            }
            Text("Enrollment code: \(presentation.locatorCode)")
                .textSelection(.enabled)
            Text("Expires at: \(presentation.expiresAt)")
            HStack {
                Button("Copy enrollment code") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(
                        presentation.locatorCode,
                        forType: .string
                    )
                }
                if let verificationURL = presentation.verificationURL {
                    Button("Open verification page") {
                        openURL(verificationURL)
                    }
                }
            }
        }
    }
}
