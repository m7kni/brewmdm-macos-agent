import AppKit
import BrewMDMXPC
import SwiftUI

struct BrewMDMNoticesView: View {
  @ObservedObject var model: BrewMDMNoticesModel
  @Environment(\.scenePhase) private var scenePhase
  @State private var windowVisible = false

  var body: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 16) {
        if model.receiptFailed {
          Text("A receipt could not be confirmed. Refresh to check its status.")
        }
        if let snapshot = model.snapshot {
          messages(snapshot)
          pendingChanges(snapshot)
        } else {
          Text(model.busy ? "Checking for notices…" : "Notices and pending changes are unavailable.")
        }
        Button("Refresh notices") { Task { await model.refresh() } }
          .disabled(model.busy)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(24)
    }
    .background(BrewMDMNoticeWindowVisibility { windowVisible = $0 })
    .task { await model.refresh() }
  }

  @ViewBuilder
  private func messages(_ snapshot: BrewMDMNoticeSnapshot) -> some View {
    Text("Messages").font(.headline)
    ForEach(snapshot.messages) { message in
      BrewMDMNoticeRow(message: message, model: model, windowVisible: windowVisible && scenePhase == .active)
    }
    if snapshot.messagesTruncated {
      Text("Not all messages could be shown.").foregroundStyle(.secondary)
    } else if snapshot.messages.isEmpty {
      Text("No messages.").foregroundStyle(.secondary)
    }
  }

  @ViewBuilder
  private func pendingChanges(_ snapshot: BrewMDMNoticeSnapshot) -> some View {
    Divider()
    Text("Pending OS updates").font(.headline)
    switch snapshot.osUpdateState {
    case .unknown: Text("The OS update list may be incomplete.")
    case .notEnrolled: Text("This Mac is not enrolled for managed OS updates.")
    case .known:
      if snapshot.osUpdates.isEmpty { Text("No pending OS updates.") }
    }
    ForEach(snapshot.osUpdates.indices, id: \.self) { index in
      let update = snapshot.osUpdates[index]
      VStack(alignment: .leading) {
        Text(verbatim: "macOS \(update.targetOsVersion)")
        if let build = update.targetBuildVersion { Text(verbatim: "Build \(build)") }
        Text(verbatim: "Local deadline: \(update.deadlineLocal)")
      }
    }
    Divider()
    Text("Pending Homebrew changes").font(.headline)
    ForEach(snapshot.operations.indices, id: \.self) { index in
      let operation = snapshot.operations[index]
      VStack(alignment: .leading) {
        Text(verbatim: "\(operation.action.rawValue.capitalized) \(operation.packageIdentity)")
        Text(verbatim: "\(operation.packageKind.rawValue.capitalized) · \(operation.state.rawValue.capitalized)")
        if let start = operation.notBefore { Text(verbatim: "Not before: \(start)") }
        Text(verbatim: "Expires: \(operation.expiresAt)")
      }
    }
    if snapshot.operationsTruncated {
      Text("Not all Homebrew changes could be shown.")
    } else if snapshot.operations.isEmpty {
      Text("No pending Homebrew changes.")
    }
  }
}

private struct BrewMDMNoticeRow: View {
  let message: BrewMDMNoticeSnapshot.Message
  @ObservedObject var model: BrewMDMNoticesModel
  let windowVisible: Bool
  @State private var inViewport = false

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(verbatim: message.title).font(.subheadline.bold())
      Text(verbatim: message.body).fixedSize(horizontal: false, vertical: true)
      if let deadline = message.deadlineText { Text(verbatim: deadline) }
      if message.acknowledged {
        Text("Acknowledged").foregroundStyle(.secondary)
      } else {
        Button("Acknowledge") { Task { await model.acknowledge(message.id) } }
          .disabled(model.busy)
      }
    }
    .onScrollVisibilityChange(threshold: 0.1) { inViewport = $0 }
    .onChange(of: inViewport && windowVisible, initial: true) { _, presented in
      model.setVisibility(message.id, isVisible: presented)
      if presented { Task { await model.flushVisibleReceipts() } }
    }
    .onDisappear { model.setVisibility(message.id, isVisible: false) }
  }
}

/// The window containing the pane must be visible and key, not just the app active.
private struct BrewMDMNoticeWindowVisibility: NSViewRepresentable {
  let changed: @MainActor (Bool) -> Void

  func makeNSView(context _: Context) -> Probe {
    let view = Probe(frame: .zero)
    view.changed = changed
    return view
  }

  func updateNSView(_ view: Probe, context _: Context) { view.changed = changed }

  final class Probe: NSView {
    var changed: (@MainActor (Bool) -> Void)?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      let center = NotificationCenter.default
      center.removeObserver(self)
      if let window {
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                     NSWindow.didChangeOcclusionStateNotification] {
          center.addObserver(self, selector: #selector(sample(_:)), name: name, object: window)
        }
      }
      sample(nil)
    }

    @objc private func sample(_: NSNotification?) {
      Task { @MainActor [weak self] in
        guard let self else { return }
        self.changed?(self.window.map { $0.isKeyWindow && $0.isVisible && $0.occlusionState.contains(.visible) } ?? false)
      }
    }
  }
}
