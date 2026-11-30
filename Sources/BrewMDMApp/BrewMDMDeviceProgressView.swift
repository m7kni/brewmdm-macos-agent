import BrewMDMXPC
import Foundation
import SwiftUI

struct BrewMDMDeviceProgressView: View {
  let setup: BrewMDMSetupProgress?
  let pendingApps: [BrewMDMPendingApp]

  var body: some View {
    if let setup {
      BrewMDMInsetPanel {
        Text("Setup progress").font(.headline)
        if let readAt = setup.cachedReadAt {
          Text("Cached setup progress (read \(readAt, style: .relative) ago)")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        ForEach(setup.tasks) { row in
          VStack(alignment: .leading, spacing: 4) {
            LabeledContent(row.task.title, value: row.state.title)
            if let nextStep = row.nextStep.instructions {
              Text(nextStep).font(.caption).foregroundStyle(.secondary)
            }
          }
          .accessibilityElement(children: .combine)
        }
      }
    }
    if !pendingApps.isEmpty {
      BrewMDMInsetPanel {
        Text("Pending app updates").font(.headline)
        ForEach(pendingApps) { app in
          VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: app.title).font(.subheadline)
            LabeledContent("Pending update", value: app.updateVersion)
            LabeledContent("App status", value: app.runningState.title)
            if let deadline = app.deadline {
              LabeledContent("Deadline") {
                Text(Date(timeIntervalSince1970: TimeInterval(deadline)).formatted())
              }
            }
          }
          .accessibilityElement(children: .combine)
        }
      }
    }
  }
}

private extension BrewMDMSetupProgress.Task {
  var title: String {
    switch self {
    case .enrolment: "Enrolment"
    case .agent: "BrewMDM agent"
    case .policy: "First policy"
    case .software: "Required software"
    }
  }
}

private extension BrewMDMSetupProgress.State {
  var title: String {
    switch self {
    case .done: "Done"
    case .waiting: "Waiting"
    case .failed: "Failed"
    case .expired: "Expired"
    case .noContact: "No contact"
    case .notRequired: "Not required"
    }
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

private extension BrewMDMPendingApp.RunningState {
  var title: String {
    switch self {
    case .running: "Running"
    case .notRunning: "Not running"
    case .unknown: "Unknown"
    }
  }
}
