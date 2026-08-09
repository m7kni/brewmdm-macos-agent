import AppKit
import BrewMDMXPC
import SwiftUI

struct BrewMDMStatusView: View {
  @ObservedObject var viewModel: BrewMDMStatusViewModel
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      switch viewModel.status {
      case .awaitingApproval(let presentation):
        approvalTakeover(presentation)
      case .notConverging:
        attentionPopover
      case .failedClosed:
        BrewMDMStatusHero(
          presentation: hero,
          size: .popover
        )
        openMainWindowButton
        copyDiagnosticsButton
      case .unavailable:
        unavailablePopover
      case .enrolled
      where viewModel.snapshot?.compliance == .compliant
        && viewModel.activeOperation?.state == .running:
        if let operation = viewModel.activeOperation {
          operationPopover(operation)
        }
      case .starting, .enrolled:
        BrewMDMStatusHero(presentation: hero, size: .popover)
        if viewModel.snapshot?.compliance == .nonCompliant {
          complianceAttention
        }
        if let operation = viewModel.activeOperation {
          BrewMDMOperationCard(operation: operation)
        }
        checkInFigures
        standardActions
      }
    }
    .padding(14)
    .frame(width: 340)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("brewmdm-status-popover")
  }

  private var hero: BrewMDMStatusHeroPresentation {
    BrewMDMNativePresentation.hero(
      status: viewModel.status,
      snapshot: viewModel.snapshot,
      surface: .popover
    )
  }

  private var attentionPopover: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Label("BrewMDM", systemImage: hero.symbol)
          .font(.headline)
        Spacer()
        BrewMDMStatusPill(text: "Needs attention", tone: .warning)
      }
      BrewMDMInsetPanel(fill: BrewMDMStatusTone.warning.tintColor) {
        Text(hero.title)
          .font(.subheadline.weight(.semibold))
        Text(hero.detail)
          .font(.caption)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("brewmdm-current-blocking-reason")
      }
      .accessibilityIdentifier("brewmdm-status-hero")
      checkInRow
      openMainWindowButton
      copyDiagnosticsButton
    }
  }

  private var complianceAttention: some View {
    BrewMDMInsetPanel(fill: BrewMDMStatusTone.warning.tintColor) {
      Text("The daemon did not say why this Mac is not compliant.")
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("brewmdm-current-blocking-reason")
    }
  }

  private var unavailablePopover: some View {
    VStack(alignment: .leading, spacing: 12) {
      BrewMDMStatusHero(presentation: hero, size: .popover)
      if let lastKnown = BrewMDMNativePresentation.lastKnownState(viewModel.snapshot) {
        LabeledContent("Last known state", value: lastKnown)
      }
      Text("Retrying automatically.")
        .font(.caption)
        .foregroundStyle(.secondary)
      Button(viewModel.isRefreshing ? "Refreshing…" : "Try again") {
        Task { await viewModel.refresh() }
      }
      .buttonStyle(.borderedProminent)
      .tint(BrewMDMNativeColors.accent)
      .disabled(viewModel.isRefreshing)
      .frame(maxWidth: .infinity)
    }
  }

  private func operationPopover(
    _ operation: BrewMDMDaemonOperationSummary
  ) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Label("BrewMDM", systemImage: "checkmark.shield")
          .font(.headline)
        Spacer()
        if let operationSummaryLine {
          Text(operationSummaryLine)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
      BrewMDMOperationCard(operation: operation)
      if let completed = viewModel.completedOperations.first {
        LabeledContent("Last completed") {
          Text(completed.targetIdentity)
            .font(.caption.monospaced())
        }
      }
      openMainWindowButton
    }
  }

  private var operationSummaryLine: String? {
    viewModel.snapshot?.lastCheckInAt.map {
      "Enrolled · compliant · \(shortTime($0))"
    }
  }

  private func approvalTakeover(
    _ presentation: BrewMDMEnrollmentPresentation
  ) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      BrewMDMStatusHero(presentation: hero, size: .popover)
      if presentation.locatorRotated {
        Label(
          "Enrollment code rotated. The previous code is invalid.",
          systemImage: "arrow.trianglehead.2.clockwise.rotate.90"
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      }
      TimelineView(.periodic(from: .now, by: 1)) { context in
        let countdown = expiryCountdown(
          expiresAt: presentation.expiresAt,
          now: context.date
        )
        VStack(spacing: 10) {
          BrewMDMInsetPanel {
            Text(presentation.locatorCode)
              .font(.title2.weight(.semibold).monospaced())
              .tracking(1.2)
              .textSelection(.enabled)
              .frame(maxWidth: .infinity)
              .accessibilityIdentifier("brewmdm-enrollment-code")
          }
          LabeledContent("Expires in", value: countdown)
            .font(.caption)
            .monospacedDigit()
            .accessibilityIdentifier("brewmdm-enrollment-expiry")
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
          "Enrollment code, \(spelledOut(presentation.locatorCode)), expires in \(countdown)"
        )
        .accessibilityRespondsToUserInteraction(false)
      }
      Button {
        copy(presentation.locatorCode)
      } label: {
        Label("Copy code", systemImage: "doc.on.doc")
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
      .tint(BrewMDMNativeColors.accent)
      Text(
        "A new code is issued when this one expires. Nothing is installed or changed until this Mac is approved."
      )
      .font(.caption)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    }
  }

  @ViewBuilder
  private var checkInFigures: some View {
    if let checkIn = viewModel.snapshot?.lastCheckInAt {
      BrewMDMFigure(value: shortTime(checkIn), label: "Check-in", compact: true)
    }
  }

  @ViewBuilder
  private var checkInRow: some View {
    if let checkIn = viewModel.snapshot?.lastCheckInAt {
      LabeledContent("Last check-in", value: shortTime(checkIn))
    }
  }

  private var standardActions: some View {
    VStack(spacing: 7) {
      openMainWindowButton
      HStack {
        Button(viewModel.isRefreshing ? "Refreshing…" : "Refresh") {
          Task { await viewModel.refresh() }
        }
        .disabled(viewModel.isRefreshing)
        .frame(maxWidth: .infinity)
        Button("Quit") { NSApp.terminate(nil) }
          .frame(maxWidth: .infinity)
      }
    }
  }

  private var openMainWindowButton: some View {
    Button {
      openWindow(id: BrewMDMApp.mainWindowID)
    } label: {
      Label("Open BrewMDM", systemImage: "macwindow")
        .frame(maxWidth: .infinity)
    }
    .buttonStyle(.borderedProminent)
    .tint(BrewMDMNativeColors.accent)
    .accessibilityIdentifier("brewmdm-open-main-window")
  }

  private var copyDiagnosticsButton: some View {
    Button {
      copy(
        BrewMDMNativePresentation.diagnosticsText(
          status: viewModel.status,
          snapshot: viewModel.snapshot,
          connection: viewModel.daemonConnection,
          isSnapshotStale: viewModel.isSnapshotStale
        ))
    } label: {
      Label("Copy diagnostics", systemImage: "doc.on.doc")
        .frame(maxWidth: .infinity)
    }
    .accessibilityIdentifier("brewmdm-copy-diagnostics")
  }

  private func copy(_ value: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
  }

  private func shortTime(_ timestamp: UInt64) -> String {
    Date(timeIntervalSince1970: TimeInterval(timestamp)).formatted(
      date: .omitted,
      time: .shortened
    )
  }

  private func expiryCountdown(expiresAt: UInt64, now: Date) -> String {
    let remaining = max(0, Int64(expiresAt) - Int64(now.timeIntervalSince1970))
    return "\(remaining / 60)m \(remaining % 60)s"
  }

  private func spelledOut(_ value: String) -> String {
    value.map { $0 == "-" ? "dash" : String($0) }.joined(separator: ", ")
  }
}
