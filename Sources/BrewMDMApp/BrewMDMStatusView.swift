import AppKit
import BrewMDMProtocol
import BrewMDMXPC
import SwiftUI
import UniformTypeIdentifiers

struct BrewMDMMainView: View {
  @Environment(\.scenePhase) private var scenePhase
  @ObservedObject var viewModel: BrewMDMStatusViewModel
  @State private var selection: BrewMDMMainDestination? = .overview
  @State private var catalogueSearch = ""
  @State private var pendingInstall: CatalogueEntryV1?
  @State private var softwareTab = BrewMDMSoftwareTab.catalogue
  @State private var showsSignedPackages = false
  @State private var requestKind = CataloguePackageKindV1.formula
  @State private var requestIdentity = ""
  @State private var requestJustification = ""
  @State private var diagnosticsExportFailed = false
  @AppStorage(BrewMDMNotificationCategory.operations.preferenceKey)
  private var operationNotifications = true
  @AppStorage(BrewMDMNotificationCategory.requests.preferenceKey)
  private var requestNotifications = true
  @AppStorage(BrewMDMNotificationCategory.updates.preferenceKey)
  private var updateNotifications = true

  var body: some View {
    NavigationSplitView {
      List(selection: $selection) {
        Section("This Mac") {
          ForEach(BrewMDMMainDestination.allCases) { destination in
            NavigationLink(value: destination) {
              Label(destination.title, systemImage: destination.symbol)
            }
            .disabled(!isEnabled(destination))
          }
        }
      }
      .navigationSplitViewColumnWidth(min: 200, ideal: 200, max: 200)
      .safeAreaInset(edge: .bottom) {
        VStack(spacing: 8) {
          Divider()
          BrewMDMSidebarStatusLine(
            text: sidebarStatus.text,
            tone: sidebarStatus.tone
          )
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
      }
      .accessibilityIdentifier("brewmdm-sidebar")
    } detail: {
      VStack(spacing: 0) {
        if let presentation = viewModel.catalogueActionMessage {
          catalogueActionBanner(presentation)
            .padding([.horizontal, .top])
        }
        destinationContent
      }
      .navigationTitle(currentDestination.title)
      .toolbar {
        ToolbarItem(placement: .primaryAction) {
          Button(viewModel.isRefreshing ? "Refreshing…" : "Refresh") {
            Task { await viewModel.refresh() }
          }
          .disabled(viewModel.isRefreshing)
        }
      }
    }
    .tint(BrewMDMNativeColors.accent)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("brewmdm-main-window")
    .frame(minWidth: 860, minHeight: 560)
    .onChange(of: viewModel.status) { _, _ in
      keepSelectionAvailable()
    }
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
    .alert("Diagnostics export failed", isPresented: $diagnosticsExportFailed) {
      Button("OK") {}
    } message: {
      Text("The diagnostics bundle could not be saved.")
    }
  }

  private var currentDestination: BrewMDMMainDestination {
    selection ?? .overview
  }

  private var sidebarStatus: (text: String, tone: BrewMDMStatusTone) {
    let base = BrewMDMNativePresentation.sidebarStatus(
      status: viewModel.status,
      snapshot: viewModel.snapshot,
      connection: viewModel.daemonConnection
    )
    guard viewModel.daemonConnection == .connected,
      case .enrolled = viewModel.status,
      let checkIn = viewModel.snapshot?.lastCheckInAt,
      viewModel.snapshot?.compliance == .compliant
    else {
      return base
    }
    return ("Enrolled · checked in \(BrewMDMNativePresentation.checkInText(checkIn))", base.tone)
  }

  @ViewBuilder
  private var destinationContent: some View {
    switch currentDestination {
    case .overview:
      overview
    case .software:
      softwarePane
    case .activity:
      scrollablePane { activityPane }
    case .enrollment:
      scrollablePane { enrollmentPane }
    case .diagnostics:
      scrollablePane { diagnosticsPane }
    case .settings:
      scrollablePane { settingsPane }
    }
  }

  private var overview: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        if viewModel.daemonConnection == .connected, viewModel.snapshot?.scriptRunning == true {
          Label("A managed script is running", systemImage: "terminal")
        }
        switch viewModel.status {
        case .unavailable:
          unavailableOverview
        case .awaitingApproval:
          enrollmentPane
        case .notConverging(.reportDeliveryWaiting):
          normalOverview
        case .notConverging, .failedClosed:
          blockedOverview
        case .starting, .notConfigured, .enrolled:
          normalOverview
        }
        BrewMDMNoticesView(model: viewModel.notices)
        if scenePhase == .active, let client = viewModel.pendingNativeUpdatesClient {
          BrewMDMPendingNativeUpdatesRead(client: client)
        } else {
          BrewMDMPendingNativeUpdatesSection(packet: nil)
        }
        if viewModel.canReadSetupProgress {
          BrewMDMSetupProgressView(progress: viewModel.setupProgress)
            .task(id: viewModel.setupProgressReadID) { [readID = viewModel.setupProgressReadID] in
              await viewModel.refreshSetupProgress(for: readID)
            }
            .onDisappear { viewModel.clearSetupProgress() }
        }
      }
      .padding(24)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private var normalOverview: some View {
    VStack(alignment: .leading, spacing: 18) {
      VStack(alignment: .leading, spacing: 14) {
        BrewMDMStatusHero(presentation: windowHero)
        if let checkIn = viewModel.snapshot?.lastCheckInAt {
          HStack(spacing: 30) {
            BrewMDMFigure(value: BrewMDMNativePresentation.checkInText(checkIn), label: "Last check-in")
            if let counts = viewModel.catalogueCounts {
              BrewMDMFigure(value: "\(counts.available)", label: "Available software")
              BrewMDMFigure(
                value: counts.installed.map(String.init) ?? "—",
                label: "Installed software"
              )
            }
          }
        }
        if viewModel.catalogueCounts?.isStale == true {
          Text("Software counts are from a cached catalogue and may be out of date.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("brewmdm-catalogue-counts-stale")
        }
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("brewmdm-compliance-detail")

      endpointLogStreamPanel

      if viewModel.snapshot?.compliance == .nonCompliant {
        BrewMDMInsetPanel(fill: BrewMDMStatusTone.warning.tintColor) {
          Text(
            viewModel.complianceReason
              ?? "The daemon did not say why this Mac is not compliant."
          )
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("brewmdm-current-blocking-reason")
        }
      }

      if let emailURL = viewModel.administratorContactActionURL
      {
        Link("Contact administrator", destination: emailURL)
          .accessibilityIdentifier("brewmdm-administrator-contact")
      }

      if viewModel.status.isEnrolled {
        if !viewModel.upgradeDeferrals.isEmpty {
          deferredUpgradesPanel
        }
        recentActivityPanel
        requestSummaryPanel
      }
    }
  }

  private var blockedOverview: some View {
    VStack(alignment: .leading, spacing: 18) {
      BrewMDMStatusHero(presentation: windowHero)
        .accessibilityIdentifier("brewmdm-compliance-detail")
      BrewMDMInsetPanel {
        Text("Details for your administrator")
          .font(.headline)
        LabeledContent(
          "Reason",
          value: viewModel.snapshot?.blockingReason?.rawValue ?? "failed-closed"
        )
        .monospaced()
        if let checkIn = viewModel.snapshot?.lastCheckInAt {
          LabeledContent("Last check-in", value: formattedDate(checkIn))
        }
      }
      copyDiagnosticsButton
    }
  }

  private var unavailableOverview: some View {
    VStack(alignment: .leading, spacing: 18) {
      BrewMDMStatusHero(presentation: windowHero)
        .accessibilityIdentifier("brewmdm-compliance-detail")
      BrewMDMInsetPanel {
        Text("What is unavailable")
          .font(.headline)
        unavailableLine("Enrollment and compliance state", symbol: "xmark.circle")
        unavailableLine(
          "The software catalogue, installs and requests",
          symbol: "xmark.circle"
        )
        unavailableLine("Operation history", symbol: "xmark.circle")
        Divider()
        unavailableLine(
          "Enforcement continues without this app running",
          symbol: "checkmark.circle"
        )
      }
      if let lastKnown = BrewMDMNativePresentation.lastKnownState(viewModel.snapshot) {
        LabeledContent("Last known state", value: lastKnown)
      }
      HStack {
        refreshButton
        Button("Open Diagnostics") { selection = .diagnostics }
        copyDiagnosticsButton
      }
      Text(
        "Retrying on its own in the background. If it stays like this after a restart, Diagnostics has the connection detail your administrator will ask for."
      )
      .font(.caption)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    }
  }

  private var deferredUpgradesPanel: some View {
    GroupBox("Deferred upgrades") {
      VStack(alignment: .leading, spacing: 9) {
        ForEach(viewModel.upgradeDeferrals, id: \.presentationID) { deferral in
          BrewMDMUpgradeDeferralCard(deferral: deferral)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .accessibilityIdentifier("brewmdm-upgrade-deferrals")
  }

  private var recentActivityPanel: some View {
    GroupBox("Recent activity") {
      VStack(alignment: .leading, spacing: 9) {
        if let active = viewModel.activeOperation {
          operationRow(active)
        }
        if let recent = viewModel.completedOperations.first {
          operationRow(recent)
        }
        if viewModel.activeOperation == nil && viewModel.completedOperations.isEmpty {
          Text("Operations appear here once BrewMDM has done something on this Mac.")
            .foregroundStyle(.secondary)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  @ViewBuilder
  private var endpointLogStreamPanel: some View {
    if viewModel.snapshot != nil {
      GroupBox("Endpoint log streaming") {
        VStack(alignment: .leading, spacing: 8) {
          LabeledContent("State", value: viewModel.endpointLogStreamStateText)
          if let expiresAt = viewModel.endpointLogStreamExpiresAtDisplayText {
            LabeledContent("Expires at", value: expiresAt)
          }
          LabeledContent(
            "Delivery health",
            value: viewModel.endpointLogStreamDeliveryHealthText
          )
          LabeledContent(
            "Last acknowledged sequence",
            value: viewModel.endpointLogStreamLastAcknowledgedSequenceText
          )
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .accessibilityIdentifier("brewmdm-endpoint-log-stream-status")
    }
  }

  @ViewBuilder
  private var requestSummaryPanel: some View {
    GroupBox("Your requests") {
      switch viewModel.cataloguePresentation {
      case .loading:
        ProgressView("Loading authorised catalogue…")
          .frame(maxWidth: .infinity, alignment: .leading)
      case .available(_, let requests, _):
        VStack(alignment: .leading, spacing: 9) {
          if requests.isEmpty {
            Text("You have not asked for anything yet.")
              .foregroundStyle(.secondary)
          } else {
            ForEach(requests, id: \.requestId) { request in
              HStack {
                Text(request.identity)
                  .font(.caption.monospaced())
                Spacer()
                requestPill(request.state)
              }
            }
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      case .unavailable(let reason):
        Text(reason)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
  }

  private var softwarePane: some View {
    VStack(spacing: 0) {
      Picker("Software", selection: $softwareTab) {
        ForEach(BrewMDMSoftwareTab.allCases) { tab in
          Text(tab.title).tag(tab)
        }
      }
      .pickerStyle(.segmented)
      .padding()

      switch softwareTab {
      case .catalogue:
        Picker("Catalogue source", selection: $showsSignedPackages) {
          Text("Homebrew").tag(false)
          Text("Packages and App Store").tag(true)
        }
        .pickerStyle(.segmented)
        .padding([.horizontal, .bottom])
        if !showsSignedPackages {
          catalogueList
        } else if viewModel.status.isEnrolled, let model = viewModel.managedCatalogueModel {
          BrewMDMManagedCatalogueView(model: model)
        } else {
          Text("This catalogue is unavailable until the daemon is connected and enrolled.")
            .foregroundStyle(.secondary)
            .padding()
        }
      case .requests:
        requestList
      }
    }
  }

  private var catalogueList: some View {
    List {
      switch viewModel.cataloguePresentation {
      case .loading:
        ProgressView("Loading authorised catalogue…")
      case .available(let entries, _, _):
        let filtered = filteredEntries(entries)
        let required = filtered.filter(\.required)
        let available = filtered.filter { !$0.required }

        if entries.isEmpty {
          Text("Your administrator has not authorised any software for this Mac yet.")
            .foregroundStyle(.secondary)
        } else if filtered.isEmpty {
          Text("No authorised software matches this search.")
            .foregroundStyle(.secondary)
        } else {
          Section {
            ForEach(required, id: \.brewMDMStableID) { entry in
              BrewMDMCatalogueRow(
                entry: entry,
                disposition: catalogueDisposition(for: entry),
                install: { pendingInstall = entry },
                installDisabled: viewModel.isCatalogueActionRunning
              )
            }
          } header: {
            BrewMDMCatalogueSectionHeader(
              title: "Required by policy",
              count: required.count,
              note: "Installed for you automatically"
            )
            .accessibilityIdentifier("brewmdm-catalogue-section-required")
          }

          Section {
            ForEach(available, id: \.brewMDMStableID) { entry in
              BrewMDMCatalogueRow(
                entry: entry,
                disposition: catalogueDisposition(for: entry),
                install: { pendingInstall = entry },
                installDisabled: viewModel.isCatalogueActionRunning
              )
            }
          } header: {
            BrewMDMCatalogueSectionHeader(
              title: "Available to install",
              count: available.count,
              note: "Approved for you already — no ticket needed"
            )
            .accessibilityIdentifier("brewmdm-catalogue-section-available")
          }
        }

        Section {
          Text("Nothing installs until the server authorises it.")
            .font(.caption)
            .foregroundStyle(.secondary)
        } footer: {
          Text(catalogueCountText(filteredCount: filtered.count, totalCount: entries.count))
        }
      case .unavailable(let reason):
        Text(reason)
        Text(
          "Formula installation and package requests cannot be started until the daemon supplies an authorised catalogue."
        )
        .foregroundStyle(.secondary)
      }
    }
    .listStyle(.inset)
    .searchable(
      text: $catalogueSearch,
      prompt: "Search \(catalogueSearchCount) packages"
    )
    .accessibilityIdentifier("brewmdm-catalogue-list")
  }

  private var requestList: some View {
    List {
      switch viewModel.cataloguePresentation {
      case .loading:
        ProgressView("Loading authorised catalogue…")
      case .available(_, let requests, let justificationUTF8BytesMaximum):
        Section {
          requestForm(justificationUTF8BytesMaximum: justificationUTF8BytesMaximum)
        }
        .accessibilityIdentifier("brewmdm-request-form")

        Section("Your requests") {
          if requests.isEmpty {
            Text("You have not asked for anything yet.")
              .foregroundStyle(.secondary)
          } else {
            ForEach(requests, id: \.requestId) { request in
              requestOutcome(request)
            }
          }
        }
      case .unavailable(let reason):
        Text(reason)
        Text(
          "Formula installation and package requests cannot be started until the daemon supplies an authorised catalogue."
        )
        .foregroundStyle(.secondary)
      }
    }
    .listStyle(.inset)
    .accessibilityIdentifier("brewmdm-request-list")
  }

  private var activityPane: some View {
    VStack(alignment: .leading, spacing: 16) {
      if viewModel.daemonConnection == .connected, !viewModel.upgradeDeferrals.isEmpty {
        deferredUpgradesPanel
      }
      GroupBox("Current operation") {
        VStack(alignment: .leading, spacing: 12) {
          if viewModel.daemonConnection == .connected, viewModel.snapshot?.scriptRunning == true {
            Label("A managed script is running", systemImage: "terminal")
          }
          if viewModel.daemonConnection == .disconnected {
            Text("Operation history is unavailable while the daemon is disconnected.")
              .foregroundStyle(.secondary)
          } else if let active = viewModel.activeOperation {
            BrewMDMOperationCard(operation: active)
          } else if viewModel.snapshot?.scriptRunning != true {
            Text("Nothing is running right now.")
              .foregroundStyle(.secondary)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      GroupBox("History") {
        VStack(alignment: .leading, spacing: 12) {
          if viewModel.daemonConnection == .disconnected {
            Text("Operation history is unavailable while the daemon is disconnected.")
              .foregroundStyle(.secondary)
          } else {
            if viewModel.completedOperations.isEmpty {
              Text("Operations appear here once BrewMDM has done something on this Mac.")
                .foregroundStyle(.secondary)
            } else {
              ForEach(viewModel.completedOperations, id: \.presentationID) { operation in
                operationView(operation, heading: "Completed")
              }
            }
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("brewmdm-operation-history")
      }
    }
  }

  private var enrollmentPane: some View {
    VStack(alignment: .leading, spacing: 16) {
      BrewMDMStatusHero(presentation: windowHero)
      GroupBox("Enrollment") {
        VStack(alignment: .leading, spacing: 10) {
          if case .awaitingApproval(let presentation) = viewModel.status {
            BrewMDMApprovalTimeline(presentation: presentation, model: viewModel) { code, now in
              VStack(alignment: .leading, spacing: 10) {
                if presentation.locatorRotated {
                  Label(
                    "Enrollment code rotated. The previous code is invalid.",
                    systemImage: "arrow.trianglehead.2.clockwise.rotate.90"
                  )
                  .foregroundStyle(.secondary)
                }
                let countdown = BrewMDMEnrollmentAccessibility.countdown(
                  expiresAt: presentation.expiresAt, now: now)
                VStack(alignment: .leading, spacing: 8) {
                  LabeledContent("Enrollment code") {
                    Text(code)
                      .font(.title2.weight(.semibold).monospaced())
                      .textSelection(.enabled)
                  }
                  LabeledContent("Expires in", value: countdown)
                    .monospacedDigit()
                    .accessibilityIdentifier("brewmdm-enrollment-expiry")
                    .accessibilityRespondsToUserInteraction(false)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                  BrewMDMEnrollmentAccessibility.label(
                    code: code,
                    expiresAt: presentation.expiresAt,
                    now: now
                  )
                )
                .accessibilityIdentifier("brewmdm-enrollment-code")
                Button("Copy code") {
                  if let current = presentation.currentCode(at: .now) { copy(current) }
                }
                  .buttonStyle(.borderedProminent)
                Divider()
                Text("What happens next")
                  .font(.headline)
                ForEach(
                  Array(BrewMDMNativePresentation.enrollmentApprovalSteps.enumerated()),
                  id: \.offset
                ) { index, step in
                  HStack(alignment: .firstTextBaseline) {
                    Text("\(index + 1).")
                      .monospacedDigit()
                      .foregroundStyle(.secondary)
                      .accessibilityHidden(true)
                    Text(step)
                      .fixedSize(horizontal: false, vertical: true)
                  }
                }
                Text(BrewMDMNativePresentation.enrollmentCloseableGuidance)
                  .foregroundStyle(.secondary)
                  .fixedSize(horizontal: false, vertical: true)
                Text(
                  "A new code is issued when this one expires. Nothing is installed or changed until this Mac is approved."
                )
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
              }
            }
          } else {
            Text(enrollmentSummary)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
  }

  private var diagnosticsPane: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text(
        "Everything the companion knows, as it received it. Read-only — nothing here changes the daemon, and no value on this screen leaves your Mac unless you copy it."
      )
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      GroupBox("Local connection") {
        VStack(alignment: .leading, spacing: 8) {
          diagnosticRow(
            "statusService",
            viewModel.daemonConnection == .connected
              ? "connected"
              : "disconnected"
          )
          diagnosticRow("appStatus", viewModel.statusLabel)
          diagnosticRow("snapshotStale", viewModel.isSnapshotStale.description)
          diagnosticRow("appIdentity", BrewMDMExecutableContract.appBundleIdentifier)
          diagnosticRow("daemonIdentity", BrewMDMExecutableContract.daemonBundleIdentifier)
          diagnosticRow(
            "refreshInterval",
            "\(BrewMDMStatusViewModel.statusRefreshIntervalSeconds)s"
          )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      GroupBox("Status snapshot") {
        VStack(alignment: .leading, spacing: 8) {
          diagnosticRow("buildVariant", viewModel.snapshot?.buildVariant.rawValue)
          diagnosticRow("state", viewModel.snapshot?.state.rawValue)
          diagnosticRow("compliance", viewModel.snapshot?.compliance.rawValue)
          diagnosticRow("blockingReason", viewModel.snapshot?.blockingReason?.rawValue)
          diagnosticRow("lastCheckInAt", viewModel.snapshot?.lastCheckInAt.map(String.init))
          diagnosticRow(
            "activeOperation",
            diagnosticOperation(viewModel.snapshot?.activeOperation)
          )
          diagnosticRow(
            "recentOperation",
            diagnosticOperation(viewModel.snapshot?.recentOperation)
          )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      GroupBox("Endpoint log streaming") {
        VStack(alignment: .leading, spacing: 8) {
          diagnosticRow("state", viewModel.endpointLogStreamStateText)
          if let expiresAt = viewModel.endpointLogStreamExpiresAtText {
            diagnosticRow("expiresAt", expiresAt)
          }
          diagnosticRow(
            "deliveryHealth",
            viewModel.endpointLogStreamDeliveryHealthText
          )
          diagnosticRow(
            "lastAcknowledgedSequence",
            viewModel.endpointLogStreamLastAcknowledgedSequenceText
          )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .accessibilityIdentifier("brewmdm-endpoint-log-stream-status")
      GroupBox("Recent status changes") {
        if viewModel.statusTransitions.isEmpty {
          Text("Status changes appear after this app observes a refresh transition.")
            .foregroundStyle(.secondary)
        } else {
          VStack(alignment: .leading, spacing: 6) {
            ForEach(viewModel.statusTransitions, id: \.id) { transition in
              Text(transition.text)
            }
          }
        }
      }
      GroupBox("Build") {
        VStack(alignment: .leading, spacing: 8) {
          diagnosticRow("variant", viewModel.snapshot?.buildVariant.rawValue)
          diagnosticRow(
            "packageIdentifier",
            viewModel.snapshot?.buildVariant.installerPackageIdentifier
          )
          diagnosticRow("macOS", ProcessInfo.processInfo.operatingSystemVersionString)
          diagnosticRow("homebrewPrefix", "unavailable")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      BrewMDMCommandLineToolsView()
      exportDiagnosticsBundleButton
      copyAllDiagnosticsButton
    }
    .accessibilityIdentifier("brewmdm-diagnostics")
  }

  private var settingsPane: some View {
    VStack(alignment: .leading, spacing: 16) {
      GroupBox("About") {
        VStack(alignment: .leading, spacing: 8) {
          LabeledContent(
            "Managed by",
            value: "Your organisation's BrewMDM console"
          )
          LabeledContent("Version", value: appVersion)
          LabeledContent("Licence", value: "Apache-2.0")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      GroupBox("Notifications") {
        VStack(alignment: .leading, spacing: 8) {
          Toggle("Software changes and upgrade reminders", isOn: $operationNotifications)
          Toggle("Software request decisions", isOn: $requestNotifications)
          Toggle("Agent updates", isOn: $updateNotifications)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      Text(
        "There is nothing else to configure here. Policy, catalogue and enforcement are set by your administrator, and this app cannot change them."
      )
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      Text("Quitting BrewMDM does not stop enforcement.")
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      Button("Quit BrewMDM") { NSApp.terminate(nil) }
    }
  }

  private var windowHero: BrewMDMStatusHeroPresentation {
    BrewMDMNativePresentation.hero(
      status: viewModel.status,
      snapshot: viewModel.snapshot,
      surface: .window
    )
  }

  private func scrollablePane<Content: View>(
    @ViewBuilder content: () -> Content
  ) -> some View {
    ScrollView {
      content()
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private func isEnabled(_ destination: BrewMDMMainDestination) -> Bool {
    destination.isEnabled(
      status: viewModel.status,
      connection: viewModel.daemonConnection
    )
  }

  private func keepSelectionAvailable() {
    let resolved = currentDestination.resolvedForAvailability(
      status: viewModel.status,
      connection: viewModel.daemonConnection
    )
    guard resolved != currentDestination else {
      return
    }
    selection = resolved
  }

  private func unavailableLine(_ text: String, symbol: String) -> some View {
    Label(text, systemImage: symbol)
      .fixedSize(horizontal: false, vertical: true)
  }

  private var refreshButton: some View {
    Button(viewModel.isRefreshing ? "Refreshing…" : "Try again") {
      Task { await viewModel.refresh() }
    }
    .buttonStyle(.borderedProminent)
    .disabled(viewModel.isRefreshing)
  }

  private var copyDiagnosticsButton: some View {
    Button {
      copy(viewModel.diagnosticsText)
    } label: {
      Label("Copy diagnostics", systemImage: "doc.on.doc")
    }
    .accessibilityIdentifier("brewmdm-copy-diagnostics")
  }

  private var copyAllDiagnosticsButton: some View {
    Button {
      copy(viewModel.diagnosticsText)
    } label: {
      Label("Copy all", systemImage: "doc.on.doc")
    }
    .accessibilityIdentifier("brewmdm-copy-diagnostics")
  }

  private var exportDiagnosticsBundleButton: some View {
    Button {
      exportDiagnosticsBundle()
    } label: {
      Label("Export diagnostics bundle", systemImage: "square.and.arrow.up")
    }
    .accessibilityIdentifier("brewmdm-export-diagnostics-bundle")
  }

  private func exportDiagnosticsBundle() {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = BrewMDMAppDiagnosticsBundle.filename
    panel.allowedContentTypes = [.plainText]
    panel.begin { response in
      guard response == .OK, let url = panel.url else { return }
      let status = viewModel.status
      let snapshot = viewModel.snapshot
      let connection = viewModel.daemonConnection
      let isSnapshotStale = viewModel.isSnapshotStale
      Task {
        let succeeded = await Task.detached {
          let artifact = await BrewMDMAppDiagnosticsBundle.current(
            status: status,
            snapshot: snapshot,
            connection: connection,
            isSnapshotStale: isSnapshotStale
          )
          do {
            try artifact.write(to: url, atomically: true, encoding: .utf8)
            return true
          } catch {
            return false
          }
        }.value
        diagnosticsExportFailed = !succeeded
      }
    }
  }

  private func catalogueActionBanner(
    _ presentation: BrewMDMCatalogueActionPresentation
  ) -> some View {
    HStack(alignment: .top) {
      Image(
        systemName: presentation.outcome == .failure
          ? "xmark.octagon.fill"
          : "checkmark.circle.fill"
      )
      .foregroundStyle(
        presentation.outcome == .failure
          ? BrewMDMNativeColors.ember
          : BrewMDMNativeColors.success
      )
      VStack(alignment: .leading) {
        Text(presentation.title)
          .font(.headline)
        Text(presentation.message)
          .textSelection(.enabled)
      }
      Spacer()
      Button {
        viewModel.dismissCatalogueActionMessage()
      } label: {
        Label("Dismiss action result", systemImage: "xmark")
          .labelStyle(.iconOnly)
      }
      .buttonStyle(.plain)
    }
    .padding()
    .background(
      presentation.outcome == .failure
        ? BrewMDMNativeColors.emberTint
        : BrewMDMNativeColors.successTint,
      in: RoundedRectangle(cornerRadius: 8)
    )
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier(
      presentation.outcome == .failure
        ? "brewmdm-catalogue-action-failure"
        : "brewmdm-catalogue-action-success"
    )
  }

  private func requestForm(justificationUTF8BytesMaximum: UInt64) -> some View {
    VStack(alignment: .leading) {
      Text("Ask for something that is not in the catalogue")
        .font(.headline)
      Text("Your administrator decides. Nothing is installed by submitting this.")
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      Picker("Kind", selection: $requestKind) {
        Text("Formula").tag(CataloguePackageKindV1.formula)
        Text("Cask").tag(CataloguePackageKindV1.cask)
      }
      .pickerStyle(.segmented)
      TextField("Package identity", text: $requestIdentity)
      TextField("Why you need it", text: $requestJustification, axis: .vertical)
        .lineLimit(2...4)
      Text("Plain language is fine. Your administrator sees this.")
        .font(.caption)
        .foregroundStyle(.secondary)
      Text("\(requestJustification.utf8.count) / \(justificationUTF8BytesMaximum) bytes")
        .font(.caption.monospacedDigit())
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
            > justificationUTF8BytesMaximum
      )
    }
  }

  private func requestOutcome(_ request: CatalogueRequestV1) -> some View {
    HStack(alignment: .top) {
      VStack(alignment: .leading, spacing: 4) {
        Text(request.identity)
          .font(.subheadline.monospaced())
        if let detail = requestDetail(request) {
          Text(detail)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 12)
      requestPill(request.state)
    }
    .accessibilityElement(children: .contain)
  }

  private func requestPill(_ state: CatalogueRequestStateV1) -> some View {
    let presentation: (String, BrewMDMStatusTone) =
      switch state {
      case .pending: ("Pending", .warning)
      case .approved: ("Approved", .success)
      case .rejected: ("Rejected", .ember)
      case .withdrawn: ("Withdrawn", .neutral)
      }
    return BrewMDMStatusPill(text: presentation.0, tone: presentation.1)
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

  private var catalogueSearchCount: Int {
    guard case .available(let entries, _, _) = viewModel.cataloguePresentation else {
      return 0
    }
    return entries.count
  }

  private func catalogueDisposition(
    for entry: CatalogueEntryV1
  ) -> BrewMDMCatalogueDisposition {
    BrewMDMCatalogueDisposition(
      entry: entry,
      activeOperation: viewModel.activeOperation,
      installedVersion: viewModel.installedVersionPresentation(for: entry)
    )
  }

  private func catalogueCountText(filteredCount: Int, totalCount: Int) -> String {
    guard filteredCount > 0 else { return "Showing 0-0 of \(totalCount)" }
    return "Showing 1-\(filteredCount) of \(totalCount)"
  }

  private func requestDetail(_ request: CatalogueRequestV1) -> String? {
    switch request.state {
    case .pending:
      "Submitted \(relativeTime(request.createdAt))"
    case .approved:
      "Added to your catalogue. Install it from Catalogue."
    case .rejected:
      request.rejectionReason
    case .withdrawn:
      "Withdrawn before it was decided."
    }
  }

  private func relativeTime(_ timestamp: UInt64) -> String {
    let elapsed = max(0, Int(Date().timeIntervalSince1970) - Int(timestamp))
    return switch elapsed {
    case 0..<60:
      "0m ago"
    case 60..<3_600:
      "\(elapsed / 60)m ago"
    case 3_600..<86_400:
      "\(elapsed / 3_600)h ago"
    default:
      "\(elapsed / 86_400)d ago"
    }
  }

  private func operationRow(_ operation: BrewMDMDaemonOperationSummary) -> some View {
    HStack {
      Image(systemName: operationPresentation(operation).symbol)
        .foregroundStyle(operationPresentation(operation).tone.foregroundColor)
      Text(operationRowTitle(operation))
      Spacer()
      BrewMDMStatusPill(
        text: operationPresentation(operation).title,
        tone: operationPresentation(operation).tone
      )
    }
  }

  private func operationView(
    _ operation: BrewMDMDaemonOperationSummary,
    heading: String
  ) -> some View {
    VStack(alignment: .leading) {
      Text(heading)
        .font(.subheadline)
      Text(BrewMDMNativePresentation.operationTitle(operation))
      if operation.state != .offered {
        Text(operation.targetIdentity)
          .font(.caption.monospaced())
          .foregroundStyle(.secondary)
          .textSelection(.enabled)
      }
      LabeledContent("Disposition", value: operationPresentation(operation).title)
      if let detail = operationPresentation(operation).detail {
        Text(detail)
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      if operation.state == .running {
        ProgressView()
          .progressViewStyle(.linear)
          .accessibilityLabel("Running")
      }
      if let finishedAt = operation.finishedAt {
        LabeledContent("Finished", value: formattedDate(finishedAt))
      }
    }
    .accessibilityElement(children: .contain)
  }

  private func diagnosticRow(_ name: String, _ value: String?) -> some View {
    LabeledContent(name, value: value ?? "not-supplied")
      .font(.caption.monospaced())
      .textSelection(.enabled)
  }

  private func diagnosticOperation(
    _ operation: BrewMDMDaemonOperationSummary?
  ) -> String? {
    operation.map(BrewMDMNativePresentation.operationSummary)
  }

  private func operationPresentation(
    _ operation: BrewMDMDaemonOperationSummary
  ) -> BrewMDMOperationStatePresentation {
    BrewMDMNativePresentation.operationState(operation)
  }

  private func operationRowTitle(_ operation: BrewMDMDaemonOperationSummary) -> String {
    let title = BrewMDMNativePresentation.operationTitle(operation)
    return operation.state.isTerminal ? "\(title) \(operation.targetIdentity)" : title
  }

  private var appVersion: String {
    (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
      ?? "not-supplied"
  }

  private var enrollmentSummary: String {
    switch viewModel.status {
    case .starting:
      "Enrollment is starting."
    case .notConfigured:
      "Enrollment is not configured. BrewMDM is waiting for settings from your organisation."
    case .awaitingApproval:
      "Approval is required to finish enrollment."
    case .enrolled, .notConverging(.reportDeliveryWaiting):
      viewModel.snapshot?.enrollmentApprovalSource == .organisationalAuthorisation
        ? "This Mac is enrolled under an organisational authorisation."
        : "This Mac is enrolled."
    case .notConverging(let reason):
      BrewMDMNativePresentation.hero(
        status: .notConverging(reason),
        snapshot: viewModel.snapshot,
        surface: .window
      ).detail
    case .failedClosed:
      "Enrollment is blocked. Contact your administrator."
    case .unavailable:
      "Enrollment status is unavailable while the daemon cannot be reached."
    }
  }

  private func formattedDate(_ timestamp: UInt64) -> String {
    Date(timeIntervalSince1970: TimeInterval(timestamp)).formatted(
      date: .abbreviated,
      time: .standard
    )
  }


  private func copy(_ value: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
  }
}

extension BrewMDMMainDestination {
  func resolvedForAvailability(
    status: BrewMDMAppStatus,
    connection: BrewMDMDaemonConnectionPresentation
  ) -> Self {
    isEnabled(status: status, connection: connection) ? self : .overview
  }
}
