import AppKit
import BrewMDMProtocol
import BrewMDMXPC
import SwiftUI

@MainActor
private final class BrewMDMNoticesPaneModel: ObservableObject {
  typealias OpenConnection = @MainActor (@escaping @MainActor () -> Void) -> BrewMDMNoticeConnection?

  enum Screen {
    case loading
    case available(BrewMDMNoticeSnapshot)
    case unavailable
  }

  @Published private(set) var screen = Screen.loading
  @Published private(set) var sending = false
  @Published private(set) var receiptFailed = false
  private var connection: BrewMDMNoticeConnection?
  private var viewID = UUID()
  private var displayedQueue: [UUID] = []
  private var attemptedDisplay: Set<UUID> = []

  func refresh(using open: OpenConnection) {
    guard !sending else { return }
    if connection?.isOpen != true {
      close()
      let id = viewID
      connection = open { [weak self] in
        guard let self, self.viewID == id else { return }
        self.close()
      }
    }
    guard let channel = connection, channel.isOpen else {
      screen = .unavailable
      return
    }
    screen = .loading
    receiptFailed = false
    displayedQueue.removeAll()
    attemptedDisplay.removeAll()
    sending = true
    let id = viewID
    Task { [weak self] in
      let snapshot = await channel.refresh()
      guard let self, self.viewID == id else { return }
      guard channel.isOpen else { self.close(); return }
      self.screen = snapshot.map(Screen.available) ?? .unavailable
      self.sending = false
    }
  }

  func presented(_ handle: UUID) {
    guard !receiptFailed, row(handle)?.receipt.displayed == false,
          attemptedDisplay.insert(handle).inserted else { return }
    displayedQueue.append(handle)
    drain()
  }

  func acknowledge(_ handle: UUID) {
    guard let receipt = row(handle)?.receipt, receipt.displayed, !receipt.acknowledged else { return }
    report(handle, acknowledge: true)
  }

  func close() {
    viewID = UUID()
    screen = .unavailable
    sending = false
    receiptFailed = false
    displayedQueue.removeAll()
    attemptedDisplay.removeAll()
    connection?.close()
    connection = nil
  }

  private func row(_ handle: UUID) -> BrewMDMNoticeSnapshot.Message? {
    guard case .available(let snapshot) = screen else { return nil }
    return snapshot.messages.first { $0.id == handle }
  }

  private func drain() {
    guard !sending, !displayedQueue.isEmpty else { return }
    let handle = displayedQueue.removeFirst()
    report(handle, acknowledge: false)
  }

  private func report(_ handle: UUID, acknowledge: Bool) {
    guard !sending, let channel = connection, channel.isOpen else { return }
    sending = true
    let id = viewID
    Task { [weak self] in
      let receipt = await channel.report(handle, acknowledge: acknowledge)
      guard let self, self.viewID == id else { return }
      guard channel.isOpen else { self.close(); return }
      if let receipt, receipt.displayed, !acknowledge || receipt.acknowledged,
         case .available(var snapshot) = self.screen,
         let index = snapshot.messages.firstIndex(where: { $0.id == handle }),
         !snapshot.messages[index].receipt.acknowledged || receipt.acknowledged {
        snapshot.messages[index].receipt = receipt
        self.screen = .available(snapshot)
      } else {
        self.receiptFailed = true
        self.displayedQueue.removeAll()
      }
      self.sending = false
      self.drain()
    }
  }
}

@MainActor
struct BrewMDMNoticesPane: View {
  let openConnection: @MainActor (@escaping @MainActor () -> Void) -> BrewMDMNoticeConnection?
  @Environment(\.dismiss) private var dismiss
  @State private var windowVisible = false
  @StateObject private var model = BrewMDMNoticesPaneModel()

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("Messages and pending changes").font(.title2)
        Spacer()
        Button("Refresh") { model.refresh(using: openConnection) }
          .disabled(model.sending)
        Button("Close") { model.close(); dismiss() }
      }
      Divider()
      if model.receiptFailed {
        Text("A receipt could not be recorded. Refresh to check its status.")
          .foregroundStyle(.secondary)
      }
      switch model.screen {
      case .loading:
        ProgressView("Loading messages and pending changes…")
      case .unavailable:
        Text("Messages and pending changes are unavailable.")
      case .available(let snapshot):
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 14) {
            Text("Messages").font(.headline)
            ForEach(snapshot.messages) { message in
              BrewMDMNoticeRow(
                message: message, sending: model.sending, windowVisible: windowVisible,
                onDisplay: { model.presented(message.id) },
                onAcknowledge: { model.acknowledge(message.id) }
              )
            }
            if snapshot.messagesTruncated {
              Text("Not all messages could be shown.")
            } else if snapshot.messages.isEmpty {
              Text("No messages.")
            }
            Divider()
            pendingChanges(snapshot)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
    }
    .padding(20)
    .frame(width: 650, height: 520, alignment: .topLeading)
    .background(BrewMDMNoticeWindowVisibility { windowVisible = $0 })
    .onAppear { model.refresh(using: openConnection) }
    .onDisappear { model.close() }
  }

  @ViewBuilder
  private func pendingChanges(_ snapshot: BrewMDMNoticeSnapshot) -> some View {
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
    Text("Pending software changes").font(.headline)
    ForEach(snapshot.operations.indices, id: \.self) { index in
      let operation = snapshot.operations[index]
      VStack(alignment: .leading) {
        Text(verbatim: "\(operation.action.rawValue.capitalized) \(operation.packageIdentity)")
        Text(verbatim: "\(operation.packageKind.rawValue.capitalized) · \(operation.state.rawValue.capitalized)")
        if let notBefore = operation.notBefore { Text(verbatim: "Not before: \(notBefore)") }
        Text(verbatim: "Expires: \(operation.expiresAt)")
      }
    }
    if snapshot.operationsTruncated {
      Text("Not all software changes could be shown.")
    } else if snapshot.operations.isEmpty {
      Text("No pending software changes.")
    }
  }
}

@MainActor
private struct BrewMDMNoticeRow: View {
  let message: BrewMDMNoticeSnapshot.Message
  let sending: Bool
  let windowVisible: Bool
  let onDisplay: @MainActor () -> Void
  let onAcknowledge: @MainActor () -> Void
  @Environment(\.scenePhase) private var scenePhase
  @State private var inViewport = false

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(verbatim: message.title).font(.subheadline.weight(.semibold))
      Text(verbatim: message.body).fixedSize(horizontal: false, vertical: true)
      if let deadline = message.deadlineText { Text(verbatim: deadline) }
      if message.receipt.acknowledged {
        Text("Acknowledged").foregroundStyle(.secondary)
      } else {
        Button("Acknowledge") { onAcknowledge() }
          .disabled(sending || !message.receipt.displayed)
      }
    }
    .onScrollVisibilityChange(threshold: 0.1) { inViewport = $0 }
    .onChange(of: inViewport && windowVisible && scenePhase == .active, initial: true) { _, presented in
      if presented { onDisplay() }
    }
  }
}

/// Observe this pane's window, not another key window in the same app.
@MainActor
private struct BrewMDMNoticeWindowVisibility: NSViewRepresentable {
  let changed: @MainActor (Bool) -> Void

  func makeNSView(context _: Context) -> Probe {
    let view = Probe(frame: .zero)
    view.changed = changed
    return view
  }

  func updateNSView(_ view: Probe, context _: Context) {
    view.changed = changed
  }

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
      // The representable may still be under construction on the move-to-window callback.
      Task { @MainActor [weak self] in
        guard let self else { return }
        let visible = self.window.map {
          $0.isKeyWindow && $0.isVisible && $0.occlusionState.contains(.visible)
        } ?? false
        self.changed?(visible)
      }
    }
  }
}
