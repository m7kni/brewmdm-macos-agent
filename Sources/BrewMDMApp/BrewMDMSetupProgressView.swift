import BrewMDMXPC
import Foundation
import SwiftUI

struct BrewMDMSetupProgressView: View {
  let progress: BrewMDMSetupProgress?

  var body: some View {
    BrewMDMInsetPanel {
      Text("Setup progress").font(.headline)
      if let progress, progress.tasks.isEmpty {
        LabeledContent("Last read") { Text(progress.readAt.formatted()) }
          .font(.caption)
          .foregroundStyle(.secondary)
        ForEach(progress.tasks) { task in
          let row = BrewMDMSetupProgressRow(task)
          VStack(alignment: .leading, spacing: 4) {
            LabeledContent(row.title, value: row.status)
            if let software = row.software {
              Text(verbatim: software).font(.subheadline)
            }
            if let version = row.expectedVersion {
              LabeledContent("Expected version", value: version).font(.caption)
            }
            if let version = row.observedVersion {
              LabeledContent("Observed version", value: version).font(.caption)
            }
            if let evidencedAt = row.evidencedAt {
              LabeledContent("Evidence time") { Text(evidencedAt.formatted()) }.font(.caption)
            }
            if let nextStep = row.nextStep {
              Text(nextStep).font(.caption).foregroundStyle(.secondary)
            }
          }
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityElement(children: .combine)
        }
      } else {
        Text("Setup progress is unavailable. Refresh to try again.")
          .foregroundStyle(.secondary)
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("brewmdm-setup-progress")
  }
}

struct BrewMDMSetupProgressRow {
  let title: String
  let status: String
  let software: String?
  let expectedVersion: String?
  let observedVersion: String?
  let evidencedAt: Date?
  let nextStep: String?

  init(_ row: BrewMDMSetupProgress.Row) {
    switch row.task {
    case .enrolment: title = "Enrollment"
    case .agent: title = "BrewMDM agent"
    case .policy: title = "First policy"
    case .software: title = "Required software"
    }
    switch row.state {
    case .done: status = "Done"
    case .waiting: status = "Waiting"
    case .failed: status = "Failed"
    case .expired: status = "Expired"
    case .noContact: status = "No contact"
    case .notRequired: status = "Not required"
    case .unknown: status = "Unknown"
    }
    software = row.software?.name
    expectedVersion = row.software?.expectedVersion
    observedVersion = row.software?.observedVersion
    evidencedAt = row.evidencedAt
    nextStep = row.nextStep.instructions
  }
}

private extension BrewMDMSetupProgress.NextStep {
  var instructions: String? {
    switch self {
    case .none: nil
    case .wait: "No action needed yet."
    case .finishSetupAssistant: "Finish Setup Assistant on this Mac."
    case .reEnrol: "Ask your administrator about enrolling this Mac again."
    case .checkConnection: "Check that this Mac is online."
    case .checkAgent: "Check your connection, then ask your administrator to check the BrewMDM agent."
    case .reviewMatch: "Ask your administrator to check which agent is linked to this Mac."
    case .sendAgentPackage: "Ask your administrator to send the BrewMDM agent package."
    case .reviewAgentPackage: "Ask your administrator to check the BrewMDM agent package delivery."
    case .approveAgent: "Ask your administrator to approve the BrewMDM agent."
    case .reviewConfiguration: "Ask your administrator to check this Mac’s configuration."
    case .reviewPolicy: "Ask your administrator to check this Mac’s Homebrew policy."
    case .requestInventory: "Ask your administrator to request inventory from this Mac."
    case .reviewDelivery: "Ask your administrator to check the package delivery."
    case .reviewCatalogue: "Ask your administrator to check the catalogue assignment."
    }
  }
}
