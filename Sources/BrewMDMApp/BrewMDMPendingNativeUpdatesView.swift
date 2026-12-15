import BrewMDMProtocol
import BrewMDMXPC
import Foundation
import SwiftUI

/// Lives only in the active, connected Overview. Nothing is shared with the notice or upload state.
struct BrewMDMPendingNativeUpdatesRead: View {
  let client: any BrewMDMPendingNativeUpdatesRequesting
  @State private var packet: PendingNativeUpdatesResponseV1?

  var body: some View {
    BrewMDMPendingNativeUpdatesSection(packet: packet)
      .task { await readWhileVisible() }
      .onDisappear { packet = nil }
  }

  private func readWhileVisible() async {
    while !Task.isCancelled {
      packet = nil
      let response = try? await client.pendingNativeUpdates()
      guard !Task.isCancelled else { return }
      packet = response
      do {
        try await Task.sleep(for: .seconds(BrewMDMStatusViewModel.statusRefreshIntervalSeconds))
      } catch {
        return
      }
    }
  }
}

/// A distinct, informational surface. No notice receipts, selection or update controls.
struct BrewMDMPendingNativeUpdatesSection: View {
  let packet: PendingNativeUpdatesResponseV1?

  var body: some View {
    GroupBox("Pending managed app updates") {
      VStack(alignment: .leading, spacing: 8) {
        if let packet {
          if packet.state == .incomplete {
            Text("The last check could not establish all pending managed app updates.")
              .foregroundStyle(.secondary)
          } else if packet.updates.isEmpty {
            Text("No pending managed app updates were reported.").foregroundStyle(.secondary)
          }
          ForEach(packet.updates, id: \.itemId) { row in
            VStack(alignment: .leading, spacing: 4) {
              Text(verbatim: row.title).font(.headline)
              Text(verbatim: "Target version: \(row.targetVersion)")
              Text("Deadline: \(utcLabel(row.deadlineAt))")
              Text(verbatim: processLabel(row.process)).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
          }
        } else {
          Text("Pending managed app updates are unavailable.").foregroundStyle(.secondary)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private func utcLabel(_ stamp: String) -> String {
    // The strict reader already validated UTC. Preserve the persisted precision.
    String(stamp.dropLast()).replacingOccurrences(of: "T", with: " ") + " UTC"
  }

  private func processLabel(_ process: PendingNativeUpdatesProcessV1) -> String {
    switch (process.result, process.runningState, process.observedAt) {
    case (.observed, .running?, let stamp?):
      "Observed running at \(utcLabel(stamp))"
    case (.observed, .notRunning?, let stamp?):
      "Observed closed at \(utcLabel(stamp))"
    case (.stale, nil, let stamp?):
      "Old process observation from \(utcLabel(stamp))"
    default:
      "Process state unknown"
    }
  }
}
