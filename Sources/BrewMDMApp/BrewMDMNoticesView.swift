import BrewMDMProtocol
import SwiftUI

struct BrewMDMNoticesView: View {
  @ObservedObject var model: BrewMDMNoticesModel

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      GroupBox("Administrator messages") {
        VStack(alignment: .leading, spacing: 12) {
          if let packet = model.packet {
            if packet.messages.isEmpty {
              Text("No current messages.").foregroundStyle(.secondary)
            }
            ForEach(packet.messages, id: \.id) { message in
              messageRow(message)
            }
            if packet.messagesTruncated {
              Text("Not all messages are shown. Unacknowledged messages appear first.")
                .foregroundStyle(.secondary)
            }
            Button("Set up notifications") {
              Task { await model.prepareNotifications() }
            }
            Text("If notifications are off, you can also turn them on in System Settings.")
              .foregroundStyle(.secondary)
          } else {
            Text(model.isRefreshing ? "Checking for messages…" : "Messages are unavailable.")
              .foregroundStyle(.secondary)
          }
          Button("Refresh messages and pending changes") {
            Task { await model.refresh() }
          }
          .disabled(model.isRefreshing)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      if let pending = model.packet?.pendingChanges {
        pendingChanges(pending)
      } else {
        GroupBox("Pending changes") {
          Text(
            model.isRefreshing
              ? "Checking for pending changes…" : "Pending changes are unavailable."
          )
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
    }
  }

  private func messageRow(_ message: CompanionNoticesMessageV1) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(verbatim: message.title)
        .font(.headline)
        // Measure the headline so even a message taller than the viewport can qualify.
        .onScrollVisibilityChange { isVisible in
          guard isVisible else { return }
          Task { await model.messageAppeared(message.id) }
        }
      Text(verbatim: message.body)
      if let deadline = message.deadlineText {
        Text(verbatim: deadline).foregroundStyle(.secondary)
      }
      if message.acknowledged || model.acknowledgedIDs.contains(message.id) {
        Label(BrewMDMNoticesModel.acknowledgedText, systemImage: "checkmark.circle")
      } else {
        Button("Acknowledge") {
          Task { await model.acknowledge(message.id) }
        }
        .accessibilityLabel("Acknowledge message: \(message.title)")
        .disabled(model.acknowledgementInFlight.contains(message.id))
        if model.acknowledgementFailures.contains(message.id) {
          Text(BrewMDMNoticesModel.acknowledgementFailureText)
            .foregroundStyle(.secondary)
        }
      }
      Divider()
    }
    .fixedSize(horizontal: false, vertical: true)
  }

  private func pendingChanges(_ pending: CompanionNoticesPendingChangesV1) -> some View {
    GroupBox("Pending changes") {
      VStack(alignment: .leading, spacing: 8) {
        Text("macOS updates").font(.headline)
        ForEach(pending.osUpdates.indices, id: \.self) { index in
          let update = pending.osUpdates[index]
          let target = [update.targetOsVersion, update.targetBuildVersion].compactMap { $0 }.joined(
            separator: " ")
          let deadline = update.deadlineLocal.replacingOccurrences(of: "T", with: " ")
          Text("macOS \(target) - due \(deadline) (local time)")
        }
        switch pending.osUpdateState {
        case .known:
          if pending.osUpdates.isEmpty {
            Text("No enforced update deadlines.").foregroundStyle(.secondary)
          }
        case .unknown:
          Text("Some or all update deadlines are unavailable.").foregroundStyle(.secondary)
        case .notEnrolled:
          Text("No managed macOS update status.").foregroundStyle(.secondary)
        }
        Divider()
        Text("Homebrew operations").font(.headline)
        ForEach(pending.operations, id: \.id) { operation in
          Text(
            "\(operation.action.rawValue.capitalized) \(operation.packageIdentity) - \(operation.state.rawValue)"
          )
          if let start = operation.notBefore {
            Text("Not before \(start)").foregroundStyle(.secondary)
          }
        }
        if pending.operations.isEmpty {
          Text("No pending Homebrew operations.").foregroundStyle(.secondary)
        }
        if pending.operationsTruncated {
          Text("More operations are pending.").foregroundStyle(.secondary)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}
