import AppKit
import BrewMDMProtocol
import BrewMDMXPC
import Foundation
import SwiftUI
import Testing

@testable import BrewMDMApp

@Suite("BrewMDM native presentation matrix")
struct BrewMDMNativePresentationTests {
  @Test("keeps every semantic foreground legible on its light and dark tint")
  func semanticColorPairsMeetAA() {
    for pair in BrewMDMNativeColors.semanticPairs {
      #expect(contrast(pair.lightForeground, pair.lightTint) >= 4.5)
      #expect(contrast(pair.darkForeground, pair.darkTint) >= 4.5)
    }
  }

  @Test("keeps white text legible on the prominent button fill in both appearances")
  @MainActor
  func prominentButtonFillMeetsAA() {
    let white = BrewMDMNativeRGB(red: 255, green: 255, blue: 255)
    for scheme in [ColorScheme.light, .dark] {
      var environment = EnvironmentValues()
      environment.colorScheme = scheme
      let fill = BrewMDMNativeColors.prominentButtonFill.resolve(in: environment)
      let fillRGB = BrewMDMNativeRGB(
        red: Int((fill.red * 255).rounded()),
        green: Int((fill.green * 255).rounded()),
        blue: Int((fill.blue * 255).rounded())
      )
      #expect(contrast(white, fillRGB) >= 4.5, "White button text must reach 4.5:1 in \(scheme) appearance")
    }
  }

  @Test("keeps the catalogue section note legible in both appearances")
  @MainActor
  func catalogueSectionNoteMeetsAA() throws {
    for scheme in [ColorScheme.light, .dark] {
      let renderer = ImageRenderer(
        content: BrewMDMCatalogueSectionHeader(title: "Software", count: 1, note: "Available")
          .frame(width: 320)
          .padding(4)
          .background(scheme == .light ? Color.white : Color(white: 0.12))
          .environment(\.colorScheme, scheme))
      renderer.scale = 2
      let image = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
      let background = try #require(image.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
      var strongestContrast = 1.0

      // Only the trailing quarter contains the note. Sample the solid ink rather than its antialiased edges.
      for row in 0..<image.pixelsHigh {
        for column in (image.pixelsWide * 3 / 4)..<image.pixelsWide {
          if let pixel = image.colorAt(x: column, y: row)?.usingColorSpace(.sRGB) {
            strongestContrast = max(strongestContrast, contrast(rgb(pixel), rgb(background)))
          }
        }
      }

      #expect(strongestContrast >= 4.5, "Catalogue section note must reach 4.5:1 in \(scheme) appearance")
    }
  }

  @Test("names the rendered Install button after its catalogue item")
  @MainActor
  func installButtonNamesCatalogueItem() async throws {
    _ = NSApplication.shared
    let entry = CatalogueEntryV1(
      identity: "homebrew/core/example",
      kind: .formula,
      displayName: "Example Tool",
      description: nil,
      homepage: nil,
      availableVersion: "1.0",
      required: false,
      selfInstallable: true,
      selfInstallUnavailableReason: nil
    )
    let host = NSHostingView(rootView: BrewMDMCatalogueRow(
      entry: entry, disposition: .installable, install: {}, installDisabled: false
    ))
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 480, height: 80),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    defer { window.contentView = nil }

    // SwiftUI can publish the accessibility children after the first layout pass.
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(3)
    var mountedNames: [String]?
    repeat {
      host.layoutSubtreeIfNeeded()
      mountedNames = Self.accessibilityButtonNames(in: host)
      if mountedNames != nil { break }
      try await Task.sleep(for: .milliseconds(20))
    } while clock.now < deadline

    let names = try #require(mountedNames, "The mounted catalogue row must expose an accessibility button")
    #expect(names.contains("Install Example Tool"), "The Install button must name Example Tool")
  }

  @MainActor
  private static func accessibilityButtonNames(in node: Any) -> [String]? {
    if let element = node as? any NSAccessibilityProtocol {
      if element.accessibilityRole() == .button {
        return [element.accessibilityLabel(), element.accessibilityTitle()].compactMap { $0 }
      }
      let navigation = element.accessibilityChildrenInNavigationOrder() ?? []
      let children = (element.accessibilityChildren() ?? []) + navigation.map { $0 as Any }
      for child in children + NSAccessibility.unignoredChildren(from: children) {
        if let names = accessibilityButtonNames(in: child) { return names }
      }
    }
    if let button = node as? any NSAccessibilityButton {
      return [button.accessibilityLabel()].compactMap { $0 }
    }
    return nil
  }

  @Test("keeps the fixed-width popover usable at the largest accessibility text")
  @MainActor
  func popoverAccommodatesAccessibilityText() async throws {
    let snapshot = try BrewMDMDaemonStatusSnapshot.awaitingApproval(
      verificationURI: "https://brewmdm.uk/activate-device?code=K7Q4M2XZ",
      locatorCode: "K7Q4M2XZ",
      expiresAt: UInt64(Date().timeIntervalSince1970) + 600,
      locatorRotated: false
    )
    let model = BrewMDMStatusViewModel(client: StatusFixture(snapshot: snapshot))
    await model.refresh()

    let normal = NSHostingView(rootView: BrewMDMStatusView(viewModel: model))
    let accessibilityRoot = BrewMDMStatusView(viewModel: model)
      .environment(\.dynamicTypeSize, .accessibility5)
      .environment(\.sizeCategory, .accessibilityExtraExtraExtraLarge)
    let accessibility = NSHostingView(rootView: accessibilityRoot)
    normal.layoutSubtreeIfNeeded()
    accessibility.layoutSubtreeIfNeeded()

    #expect(normal.fittingSize.width == 340)
    #expect(accessibility.fittingSize.width == 340)
    #expect(accessibility.fittingSize.height > normal.fittingSize.height)
  }

  @Test("renders the disconnected popover in dark appearance without snapshot data")
  @MainActor
  func darkPopoverRenderIsFiniteAndNonempty() {
    let model = BrewMDMStatusViewModel(client: StatusFixture(snapshot: nil))
    let root = BrewMDMStatusView(viewModel: model).preferredColorScheme(.dark)
    let view = NSHostingView(rootView: root)
    view.layoutSubtreeIfNeeded()

    #expect(view.fittingSize.width.isFinite)
    #expect(view.fittingSize.height.isFinite)
    #expect(view.fittingSize.width > 0)
    #expect(view.fittingSize.height > 0)
  }
  @Test("maps running operations to honest menu-bar words")
  func mapsRunningOperationMenuBarState() throws {
    for (operation, expectedWord) in [
      (HomebrewPolicyOperationV1.install, "Installing"),
      (.uninstall, "Removing"),
      (.upgrade, nil),
      (.tapAdd, "Adding tap"),
    ] {
      let summary = try runningOperation(operation)
      let snapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
        lastCheckInAt: 1_785_751_800,
        compliance: .compliant,
        activeOperation: summary,
        recentOperation: nil
      )

      #expect(
        BrewMDMNativePresentation.menuBar(
          status: .enrolled,
          snapshot: snapshot,
          connection: .connected
        )
          == BrewMDMMenuBarPresentation(
            symbol: "arrow.down.circle",
            word: expectedWord
          )
      )
    }
  }

  @Test("presents every operation state with the closed native vocabulary")
  func mapsOperationStates() {
    let cases: [(BrewMDMDaemonOperationState, BrewMDMOperationStatePresentation)] = [
      (.offered, .init(title: "Preparing", detail: nil, symbol: "clock", tone: .neutral)),
      (.running, .init(title: "Running", detail: nil, symbol: "arrow.down.circle", tone: .accent)),
      (
        .succeeded,
        .init(title: "Succeeded", detail: nil, symbol: "checkmark.circle", tone: .success)
      ),
      (.failed, .init(title: "Failed", detail: nil, symbol: "xmark.circle", tone: .ember)),
      (.cancelled, .init(title: "Cancelled", detail: nil, symbol: "minus.circle", tone: .neutral)),
      (
        .expired,
        .init(
          title: "Expired",
          detail: "The authorisation expired before it ran.",
          symbol: "exclamationmark.triangle",
          tone: .warning
        )
      ),
      (
        .denied,
        .init(title: "Denied by policy", detail: nil, symbol: "xmark.circle", tone: .ember)
      ),
    ]

    for (state, expected) in cases {
      #expect(BrewMDMNativePresentation.operationState(state) == expected)
    }
  }

  @Test("uses action verbs only while an operation is running")
  func scopesOperationActionVerbsToRunningState() throws {
    let operationID = UUID()
    let offered = try BrewMDMDaemonOperationSummary(
      presentationID: operationID,
      operation: .install,
      targetKind: .formula,
      targetIdentity: "homebrew/core/example",
      state: .offered,
      finishedAt: nil
    )
    let running = try BrewMDMDaemonOperationSummary(
      presentationID: operationID,
      operation: .upgrade,
      targetKind: .formula,
      targetIdentity: "homebrew/core/example",
      state: .running,
      finishedAt: nil
    )
    let terminal = try BrewMDMDaemonOperationSummary(
      presentationID: operationID,
      operation: .uninstall,
      targetKind: .formula,
      targetIdentity: "homebrew/core/example",
      state: .expired,
      finishedAt: 1_785_751_800
    )

    #expect(BrewMDMNativePresentation.operationTitle(offered) == "Preparing")
    #expect(BrewMDMNativePresentation.operationTitle(running) == "Upgrading homebrew/core/example")
    #expect(BrewMDMNativePresentation.operationTitle(terminal) == "Uninstall")
  }

  @Test("terminal failures name the package and attribute the policy source")
  func presentsNamedOperationFailureReasons() throws {
    for state in [BrewMDMDaemonOperationState.denied, .failed] {
      let operation = try BrewMDMDaemonOperationSummary(
        presentationID: UUID(),
        operation: .install,
        targetKind: .formula,
        targetIdentity: "homebrew/core/example",
        state: state,
        finishedAt: 1_785_751_800
      )
      let detail = BrewMDMNativePresentation.operationState(operation).detail
      #expect(detail?.contains("homebrew/core/example") == true)
      #expect(detail?.contains("your organisation's policy") == true)
    }
  }

  @Test("announces only observed operation start and finish transitions")
  func operationAccessibilityAnnouncements() throws {
    let operationID = UUID(uuidString: "10000000-0000-4000-8000-000000000011")!
    let nextOperationID = UUID(uuidString: "10000000-0000-4000-8000-000000000012")!
    let idle = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: nil,
      compliance: .compliant,
      activeOperation: nil,
      recentOperation: nil
    )
    let running = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: nil,
      compliance: .compliant,
      activeOperation: try operationSummary(id: operationID, operation: .install, state: .running),
      recentOperation: nil
    )
    let finished = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: nil,
      compliance: .compliant,
      activeOperation: nil,
      recentOperation: try operationSummary(id: operationID, operation: .install, state: .succeeded)
    )
    let nextRunning = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: nil,
      compliance: .compliant,
      activeOperation: try operationSummary(
        id: nextOperationID, operation: .uninstall, state: .running),
      recentOperation: finished.recentOperation
    )

    #expect(BrewMDMOperationAccessibility.announcements(previous: nil, current: running).isEmpty)
    #expect(
      BrewMDMOperationAccessibility.announcements(previous: idle, current: running)
        == ["Installing homebrew/core/example"]
    )
    #expect(
      BrewMDMOperationAccessibility.announcements(previous: running, current: running).isEmpty
    )
    #expect(
      BrewMDMOperationAccessibility.announcements(previous: running, current: finished)
        == ["homebrew/core/example, Succeeded"]
    )
    #expect(
      BrewMDMOperationAccessibility.announcements(previous: finished, current: finished).isEmpty
    )
    #expect(
      BrewMDMOperationAccessibility.announcements(previous: finished, current: nextRunning)
        == ["Removing homebrew/core/example"]
    )
  }

  @Test("never presents an operation retained in a stale snapshot as live")
  func staleOperationDoesNotOverrideDisconnectedState() throws {
    let snapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: 1_785_751_800,
      compliance: .compliant,
      activeOperation: try runningOperation(.install),
      recentOperation: nil
    )

    #expect(
      BrewMDMNativePresentation.menuBar(
        status: .unavailable,
        snapshot: snapshot,
        connection: .disconnected
      )
        == BrewMDMMenuBarPresentation(
          symbol: "exclamationmark.shield",
          word: nil
        )
    )
    #expect(BrewMDMNativePresentation.lastKnownState(snapshot) == "Enrolled · compliant")
  }

  @Test("maps every closed non-running state to its stable menu-bar symbol")
  func mapsClosedMenuBarSymbols() throws {
    let awaitingSnapshot = try BrewMDMDaemonStatusSnapshot.awaitingApproval(
      verificationURI: "https://brewmdm.uk/activate-device?code=01HJKMNP",
      locatorCode: "01HJKMNP",
      expiresAt: 1_785_751_800,
      locatorRotated: false
    )
    let compliantSnapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: nil,
      compliance: .compliant,
      activeOperation: nil,
      recentOperation: nil
    )
    let nonCompliantSnapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: nil,
      compliance: .nonCompliant,
      activeOperation: nil,
      recentOperation: nil
    )
    let notConvergingSnapshot = try BrewMDMDaemonStatusSnapshot.notConverging(
      reason: .policyTrustUnavailable
    )
    let cases:
      [(
        status: BrewMDMAppStatus,
        snapshot: BrewMDMDaemonStatusSnapshot?,
        connection: BrewMDMDaemonConnectionPresentation,
        expected: BrewMDMMenuBarPresentation
      )] = [
        (
          .starting, BrewMDMDaemonStatusSnapshot(state: .starting), .connected,
          BrewMDMMenuBarPresentation(symbol: "hourglass", word: nil)
        ),
        (
          .notConfigured, BrewMDMDaemonStatusSnapshot(state: .notConfigured), .connected,
          BrewMDMMenuBarPresentation(symbol: "hourglass", word: nil)
        ),
        (
          BrewMDMAppStatus(snapshot: awaitingSnapshot),
          awaitingSnapshot,
          .connected,
          BrewMDMMenuBarPresentation(symbol: "person.badge.clock", word: "Approve")
        ),
        (
          .enrolled,
          compliantSnapshot,
          .connected,
          BrewMDMMenuBarPresentation(symbol: "checkmark.shield", word: nil)
        ),
        (
          .enrolled,
          nonCompliantSnapshot,
          .connected,
          BrewMDMMenuBarPresentation(
            symbol: "checkmark.shield.trianglebadge.exclamationmark",
            word: nil
          )
        ),
        (
          .notConverging(.policyTrustUnavailable),
          notConvergingSnapshot,
          .connected,
          BrewMDMMenuBarPresentation(
            symbol: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90",
            word: nil
          )
        ),
        (
          .failedClosed,
          BrewMDMDaemonStatusSnapshot(state: .failedClosed),
          .connected,
          BrewMDMMenuBarPresentation(symbol: "exclamationmark.shield", word: nil)
        ),
        (
          .unavailable,
          compliantSnapshot,
          .disconnected,
          BrewMDMMenuBarPresentation(symbol: "exclamationmark.shield", word: nil)
        ),
      ]

    for testCase in cases {
      #expect(
        BrewMDMNativePresentation.menuBar(
          status: testCase.status,
          snapshot: testCase.snapshot,
          connection: testCase.connection
        ) == testCase.expected
      )
    }
  }

  @Test("uses the authoritative hero copy and semantic state treatment")
  func mapsHeroStates() throws {
    let compliant = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: nil,
      compliance: .compliant,
      activeOperation: nil,
      recentOperation: nil
    )
    let nonCompliant = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: nil,
      compliance: .nonCompliant,
      activeOperation: nil,
      recentOperation: nil
    )

    #expect(
      BrewMDMNativePresentation.hero(
        status: .enrolled,
        snapshot: compliant,
        surface: .window
      )
        == BrewMDMStatusHeroPresentation(
          symbol: "checkmark.shield",
          title: "This Mac is enrolled",
          detail: "This Mac met policy at its last check.",
          tone: .accent
        )
    )
    #expect(
      BrewMDMNativePresentation.hero(
        status: .enrolled,
        snapshot: nonCompliant,
        surface: .popover
      )
        == BrewMDMStatusHeroPresentation(
          symbol: "checkmark.shield.trianglebadge.exclamationmark",
          title: "This Mac needs attention",
          detail: "It is enrolled, but it is not in line with policy.",
          tone: .warning
        )
    )

    let organisational = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: nil,
      compliance: .compliant,
      activeOperation: nil,
      recentOperation: nil,
      enrollmentApprovalSource: .organisationalAuthorisation
    )
    #expect(
      BrewMDMNativePresentation.hero(
        status: .enrolled,
        snapshot: organisational,
        surface: .window
      ).detail
        == "Enrolled under an organisational authorisation. This Mac met policy at its last check."
    )
  }

  @Test("presents a Mac waiting for its enrollment settings as waiting, not blocked")
  func presentsNotConfigured() {
    let snapshot = BrewMDMDaemonStatusSnapshot(state: .notConfigured)
    #expect(BrewMDMAppStatus(snapshot: snapshot) == .notConfigured)
    #expect(
      BrewMDMNativePresentation.hero(status: .notConfigured, snapshot: snapshot, surface: .window)
        == BrewMDMStatusHeroPresentation(
          symbol: "hourglass",
          title: "Waiting for enrollment settings",
          detail:
            "Your organisation has not sent this Mac its enrollment settings yet. BrewMDM checks again every 30 seconds.",
          tone: .neutral
        )
    )
    let sidebar = BrewMDMNativePresentation.sidebarStatus(
      status: .notConfigured, snapshot: snapshot, connection: .connected)
    #expect(sidebar.text == "Not configured")
    #expect(sidebar.tone == .neutral)
    #expect(BrewMDMNativePresentation.lastKnownState(snapshot) == "Not configured")
    let diagnostics = BrewMDMNativePresentation.diagnosticsText(
      status: .notConfigured, snapshot: snapshot, connection: .connected, isSnapshotStale: false)
    #expect(diagnostics.contains("state: not-configured"))
    #expect(diagnostics.contains("snapshotState: not-configured"))
    #expect(
      enabledDestinations(status: .notConfigured, connection: .connected)
        == [.overview, .enrollment, .diagnostics, .settings]
    )
  }

  @Test("keeps the exact enrollment approval sequence and closeable-window guidance")
  func enrollmentGuidance() {
    #expect(
      BrewMDMNativePresentation.enrollmentApprovalSteps == [
        "Send the code to whoever administers your Macs.",
        "They approve this Mac in the BrewMDM console. It cannot be approved here.",
        "You get a notification, and the menu-bar icon stops asking for approval.",
      ]
    )
    #expect(
      BrewMDMNativePresentation.enrollmentCloseableGuidance
        == "You can close this window. BrewMDM keeps waiting in the menu bar."
    )
  }

  @Test("pins destination availability for connected and disconnected states")
  func mapsDestinationAvailability() {
    #expect(
      enabledDestinations(status: .enrolled, connection: .connected)
        == Set(BrewMDMMainDestination.allCases)
    )
    #expect(
      enabledDestinations(status: .starting, connection: .connected)
        == [.overview, .enrollment, .diagnostics, .settings]
    )
    #expect(
      enabledDestinations(
        status: .notConverging(.policyTrustUnavailable),
        connection: .connected
      ) == [.overview, .activity, .enrollment, .diagnostics, .settings]
    )
    #expect(
      enabledDestinations(status: .unavailable, connection: .disconnected)
        == [.overview, .diagnostics, .settings]
    )
  }

  @Test("resolves unavailable main-window destinations to Overview")
  func resolvesUnavailableDestinations() {
    let cases:
      [(
        destination: BrewMDMMainDestination,
        status: BrewMDMAppStatus,
        connection: BrewMDMDaemonConnectionPresentation,
        expected: BrewMDMMainDestination
      )] = [
        (.software, .unavailable, .disconnected, .overview),
        (.activity, .unavailable, .disconnected, .overview),
        (.enrollment, .unavailable, .disconnected, .overview),
        (.software, .starting, .connected, .overview),
        (.software, .failedClosed, .connected, .overview),
        (.diagnostics, .unavailable, .disconnected, .diagnostics),
        (.settings, .unavailable, .disconnected, .settings),
        (.activity, .notConverging(.policyTrustUnavailable), .connected, .activity),
      ]

    for testCase in cases {
      #expect(
        testCase.destination.resolvedForAvailability(
          status: testCase.status,
          connection: testCase.connection
        ) == testCase.expected
      )
    }
  }

  @Test("copies only bounded status fields and labels a retained snapshot stale")
  func buildsBoundedDiagnostics() throws {
    let snapshot = try BrewMDMDaemonStatusSnapshot.notConverging(
      reason: .policyAuthorityChanged
    )
    let value = BrewMDMNativePresentation.diagnosticsText(
      status: .unavailable,
      snapshot: snapshot,
      connection: .disconnected,
      isSnapshotStale: true
    )

    #expect(value.contains("connection: disconnected"))
    #expect(value.contains("state: unavailable"))
    #expect(value.contains("snapshotStale: true"))
    #expect(value.contains("buildVariant: \(snapshot.buildVariant.rawValue)"))
    #expect(
      value.contains(
        "packageIdentifier: \(snapshot.buildVariant.installerPackageIdentifier)"
      )
    )
    #expect(value.contains("macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)"))
    #expect(value.contains("homebrewPrefix: unavailable"))
    #expect(value.contains("snapshotState: enrolled-not-converging"))
    #expect(value.contains("blockingReason: policy-authority-changed"))
    #expect(
      value.contains(
        "refreshIntervalSeconds: \(CompanionAppRuntimeLimitsV1.statusRefreshIntervalSeconds)"
      )
    )
  }

  @Test("exports one sanitized support artifact without secrets or personal data")
  func exportsDiagnosticsBundle() throws {
    let locatorCode = "Z9Y8X7W6"
    let verificationURI = "https://enrollment-sentinel.invalid/verify?code=Z9Y8X7W6"
    let operationID = UUID(uuidString: "00000000-0000-4000-8000-000000000027")!
    let awaitingApproval = try BrewMDMDaemonStatusSnapshot.awaitingApproval(
      verificationURI: verificationURI,
      locatorCode: locatorCode,
      expiresAt: 1_732_456_789,
      locatorRotated: false
    )
    let enrolled = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: 1_785_751_800,
      compliance: .compliant,
      activeOperation: try BrewMDMDaemonOperationSummary(
        presentationID: operationID,
        operation: .install,
        targetKind: .formula,
        targetIdentity: "homebrew/core/diagnostic-target",
        state: .running,
        finishedAt: nil
      ),
      recentOperation: nil
    )
    let versions = BrewMDMDiagnosticsExportVersions(
      agentVersion: "0.3.0-wave67.test",
      cliVersion: "0.3.0-wave67.test",
      appVersion: "0.3.0-wave67.test",
      daemonVersion: "0.3.0-wave67.test",
      protocolRevision: "protocol-test",
      operatingSystem: "macOS 26.0"
    )
    let bundle = BrewMDMAppDiagnosticsBundle.make(BrewMDMAppDiagnosticsBundleInput(
      status: BrewMDMAppStatus(snapshot: awaitingApproval),
      snapshot: awaitingApproval,
      connection: .connected,
      isSnapshotStale: false,
      diagnosticsLevel: .info,
      recentAgentLogs: "event=policy-converged secret=top-secret user=alice\n",
      appliedPolicyRevisionID: "42",
      generatedAt: 1_785_751_801,
      versions: versions
    ))
    let operationBundle = BrewMDMAppDiagnosticsBundle.make(BrewMDMAppDiagnosticsBundleInput(
      status: .enrolled,
      snapshot: enrolled,
      connection: .connected,
      isSnapshotStale: false,
      diagnosticsLevel: .info,
      recentAgentLogs: "",
      appliedPolicyRevisionID: "42",
      generatedAt: 1_785_751_801,
      versions: versions
    ))

    #expect(bundle.contains("BrewMDM diagnostics bundle v1"))
    #expect(bundle.contains("[status snapshot]"))
    #expect(bundle.contains("state: awaiting-approval"))
    #expect(bundle.contains("[applied policy]"))
    #expect(bundle.contains("revision-id: 42"))
    #expect(bundle.contains("[versions]"))
    #expect(bundle.contains("[recent agent logs]"))
    #expect(bundle.contains("event=policy-converged"))
    #expect(!bundle.contains(locatorCode))
    #expect(!bundle.contains(verificationURI))
    #expect(!bundle.contains(String(1_732_456_789)))
    #expect(!operationBundle.contains(operationID.uuidString))
    #expect(!bundle.contains("secret=top-secret"))
    #expect(!bundle.contains("user=alice"))
    for exclusion in BrewMDMDiagnosticsBundleFormat.exclusionList {
      #expect(bundle.contains("- \(exclusion)"))
    }
  }

  @Test("presents endpoint log stream state, health and sequence in copied diagnostics")
  @MainActor
  func presentsEndpointLogStreamStatus() async throws {
    let disabled = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: nil,
      compliance: .compliant,
      activeOperation: nil,
      recentOperation: nil,
      endpointLogStream: .disabled
    )
    let enabled = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: nil,
      compliance: .compliant,
      activeOperation: nil,
      recentOperation: nil,
      endpointLogStream: try BrewMDMDaemonEndpointLogStreamStatus(
        state: .enabled,
        expiresAt: 1_785_751_800,
        deliveryHealth: .transportRetrying,
        lastAcknowledgedSequence: 42
      )
    )
    let expired = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: nil,
      compliance: .compliant,
      activeOperation: nil,
      recentOperation: nil,
      endpointLogStream: try BrewMDMDaemonEndpointLogStreamStatus(
        state: .expired,
        expiresAt: 1_785_751_700,
        deliveryHealth: .terminalRefusal,
        lastAcknowledgedSequence: UInt64.max
      )
    )
    let unavailable = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: nil,
      compliance: .compliant,
      activeOperation: nil,
      recentOperation: nil,
      endpointLogStream: .statusUnavailable
    )

    let disabledModel = BrewMDMStatusViewModel(client: StatusFixture(snapshot: disabled))
    await disabledModel.refresh()
    #expect(disabledModel.endpointLogStreamStateText == "disabled")
    #expect(disabledModel.endpointLogStreamExpiresAtText == nil)
    #expect(disabledModel.endpointLogStreamExpiresAtDisplayText == nil)
    #expect(disabledModel.endpointLogStreamDeliveryHealthText == "healthy")
    #expect(disabledModel.endpointLogStreamLastAcknowledgedSequenceText == "0")
    #expect(disabledModel.diagnosticsText.contains("endpointLogStreamState: disabled"))
    #expect(!disabledModel.diagnosticsText.contains("endpointLogStreamExpiresAt:"))

    let enabledModel = BrewMDMStatusViewModel(client: StatusFixture(snapshot: enabled))
    await enabledModel.refresh()
    #expect(enabledModel.endpointLogStreamStateText == "enabled")
    #expect(enabledModel.endpointLogStreamExpiresAtText == "1785751800")
    #expect(
      enabledModel.endpointLogStreamExpiresAtDisplayText
        == Date(timeIntervalSince1970: 1_785_751_800).formatted(
          date: .abbreviated,
          time: .standard
        )
    )
    #expect(enabledModel.endpointLogStreamDeliveryHealthText == "transport-retrying")
    #expect(enabledModel.endpointLogStreamLastAcknowledgedSequenceText == "42")
    #expect(enabledModel.diagnosticsText.contains("endpointLogStreamState: enabled"))
    #expect(enabledModel.diagnosticsText.contains("endpointLogStreamExpiresAt: 1785751800"))
    #expect(enabledModel.diagnosticsText.contains("endpointLogStreamDeliveryHealth: transport-retrying"))
    #expect(enabledModel.diagnosticsText.contains("endpointLogStreamLastAcknowledgedSequence: 42"))

    let expiredModel = BrewMDMStatusViewModel(client: StatusFixture(snapshot: expired))
    await expiredModel.refresh()
    #expect(expiredModel.endpointLogStreamStateText == "expired")
    #expect(expiredModel.endpointLogStreamExpiresAtText == "1785751700")
    #expect(expiredModel.diagnosticsText.contains("endpointLogStreamState: expired"))
    #expect(expiredModel.diagnosticsText.contains("endpointLogStreamExpiresAt: 1785751700"))

    let unavailableModel = BrewMDMStatusViewModel(client: StatusFixture(snapshot: unavailable))
    await unavailableModel.refresh()
    #expect(unavailableModel.endpointLogStreamStateText == "status-unavailable")
    #expect(unavailableModel.endpointLogStreamDeliveryHealthText == "not-applicable")
  }

  @Test("records endpoint log stream state and health transitions without records")
  @MainActor
  func recordsEndpointLogStreamTransitions() async throws {
    let initial = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: nil,
      compliance: .compliant,
      activeOperation: nil,
      recentOperation: nil
    )
    let changed = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: nil,
      compliance: .compliant,
      activeOperation: nil,
      recentOperation: nil,
      endpointLogStream: try BrewMDMDaemonEndpointLogStreamStatus(
        state: .enabled,
        expiresAt: 1_785_751_800,
        deliveryHealth: .transportRetrying,
        lastAcknowledgedSequence: 42
      )
    )
    let model = BrewMDMStatusViewModel(
      client: SequencedStatusFixture(snapshots: [initial, changed])
    )

    await model.refresh()
    await model.refresh()

    #expect(model.statusTransitions.map(\.text).contains("Endpoint log stream: enabled"))
    #expect(model.statusTransitions.map(\.text).contains("Endpoint log delivery: transport-retrying"))
    #expect(model.statusTransitions.allSatisfy { !$0.text.contains("logRecords") })
  }

  @Test("excludes enrollment and remote operation identifiers from copied diagnostics")
  func diagnosticsExcludeEnrollmentAndOperationIdentifiers() throws {
    let locatorCodeSentinel = "Z9Y8X7W6"
    let verificationURISentinel =
      "https://enrollment-sentinel.invalid/verify?code=Z9Y8X7W6"
    let locatorExpirySentinel: UInt64 = 1_732_456_789
    let operationIDSentinel = UUID(uuidString: "00000000-0000-4000-8000-000000000027")!
    let awaitingApproval = try BrewMDMDaemonStatusSnapshot.awaitingApproval(
      verificationURI: verificationURISentinel,
      locatorCode: locatorCodeSentinel,
      expiresAt: locatorExpirySentinel,
      locatorRotated: false
    )
    let enrolled = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: 1_785_751_800,
      compliance: .compliant,
      activeOperation: try BrewMDMDaemonOperationSummary(
        presentationID: operationIDSentinel,
        operation: .install,
        targetKind: .formula,
        targetIdentity: "homebrew/core/diagnostic-target",
        state: .running,
        finishedAt: nil
      ),
      recentOperation: nil
    )
    let awaitingApprovalDiagnostics = BrewMDMNativePresentation.diagnosticsText(
      status: BrewMDMAppStatus(snapshot: awaitingApproval),
      snapshot: awaitingApproval,
      connection: .connected,
      isSnapshotStale: false
    )
    let enrolledDiagnostics = BrewMDMNativePresentation.diagnosticsText(
      status: .enrolled,
      snapshot: enrolled,
      connection: .connected,
      isSnapshotStale: false
    )

    for diagnostics in [awaitingApprovalDiagnostics, enrolledDiagnostics] {
      #expect(!diagnostics.contains(locatorCodeSentinel))
      #expect(!diagnostics.contains(verificationURISentinel))
      #expect(!diagnostics.contains(String(locatorExpirySentinel)))
      #expect(!diagnostics.contains(operationIDSentinel.uuidString))
    }
    #expect(awaitingApprovalDiagnostics.contains("connection: connected"))
    #expect(awaitingApprovalDiagnostics.contains("state: awaiting-approval"))
    #expect(awaitingApprovalDiagnostics.contains("snapshotState: awaiting-approval"))
    #expect(enrolledDiagnostics.contains("state: enrolled"))
    #expect(
      enrolledDiagnostics.contains(
        "activeOperation: install formula homebrew/core/diagnostic-target running"
      )
    )
  }

  @Test("includes terminal completion timestamps in diagnostics")
  func diagnosticsIncludeTerminalFinishedAt() throws {
    let finishedAt: UInt64 = 1_785_751_800
    let terminal = try BrewMDMDaemonOperationSummary(
      presentationID: UUID(),
      operation: .install,
      targetKind: .formula,
      targetIdentity: "homebrew/core/example",
      state: .expired,
      finishedAt: finishedAt
    )
    let snapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: nil,
      compliance: .compliant,
      activeOperation: nil,
      recentOperation: terminal
    )

    let value = BrewMDMNativePresentation.diagnosticsText(
      status: .enrolled,
      snapshot: snapshot,
      connection: .connected,
      isSnapshotStale: false
    )

    #expect(
      value.contains(
        "recentOperation: install formula homebrew/core/example expired finishedAt=\(finishedAt)"
      )
    )
  }

  @Test("maps catalogue rows to only authoritative execution dispositions")
  func mapsCatalogueDispositions() throws {
    let formula = catalogueEntry(
      identity: "homebrew/core/jq",
      kind: .formula,
      selfInstallable: true,
      selfInstallUnavailableReason: nil
    )
    let cask = catalogueEntry(
      identity: "homebrew/cask/firefox",
      kind: .cask,
      selfInstallable: false,
      selfInstallUnavailableReason: "Cask self-install is unavailable."
    )
    let unavailable = catalogueEntry(
      identity: "homebrew/core/locked",
      kind: .formula,
      selfInstallable: false,
      selfInstallUnavailableReason: "This formula is managed by policy."
    )
    let active = try runningOperation(.install, target: formula.identity)

    #expect(
      BrewMDMCatalogueDisposition(entry: formula, activeOperation: nil)
        == .installable
    )
    #expect(
      BrewMDMCatalogueDisposition(entry: cask, activeOperation: nil)
        == .caskManaged
    )
    #expect(
      BrewMDMCatalogueDisposition(entry: unavailable, activeOperation: nil)
        == .unavailable("This formula is managed by policy.")
    )
    #expect(
      BrewMDMCatalogueDisposition(entry: formula, activeOperation: active)
        == .installing
    )
    #expect(
      formula.brewMDMStableID
        != catalogueEntry(
          identity: formula.identity,
          kind: .cask,
          selfInstallable: false,
          selfInstallUnavailableReason: "Cask self-install is unavailable."
        ).brewMDMStableID
    )
  }

  private func enabledDestinations(
    status: BrewMDMAppStatus,
    connection: BrewMDMDaemonConnectionPresentation
  ) -> Set<BrewMDMMainDestination> {
    Set(
      BrewMDMMainDestination.allCases.filter {
        $0.isEnabled(status: status, connection: connection)
      })
  }

  private func rgb(_ color: NSColor) -> BrewMDMNativeRGB {
    BrewMDMNativeRGB(
      red: Int((color.redComponent * 255).rounded()),
      green: Int((color.greenComponent * 255).rounded()),
      blue: Int((color.blueComponent * 255).rounded())
    )
  }

  private func contrast(_ foreground: BrewMDMNativeRGB, _ background: BrewMDMNativeRGB) -> Double {
    let foregroundLuminance = luminance(foreground)
    let backgroundLuminance = luminance(background)
    return (max(foregroundLuminance, backgroundLuminance) + 0.05)
      / (min(foregroundLuminance, backgroundLuminance) + 0.05)
  }

  private func luminance(_ color: BrewMDMNativeRGB) -> Double {
    let components = [color.red, color.green, color.blue].map { component -> Double in
      let value = Double(component) / 255
      return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * components[0] + 0.7152 * components[1] + 0.0722 * components[2]
  }

  private func runningOperation(
    _ operation: HomebrewPolicyOperationV1,
    target: String = "homebrew/core/example"
  ) throws -> BrewMDMDaemonOperationSummary {
    try BrewMDMDaemonOperationSummary(
      presentationID: UUID(),
      operation: operation,
      targetKind: operation == .uninstall ? .cask : .formula,
      targetIdentity: target,
      state: .running,
      finishedAt: nil
    )
  }

  private func operationSummary(
    id: UUID,
    operation: HomebrewPolicyOperationV1,
    state: BrewMDMDaemonOperationState
  ) throws -> BrewMDMDaemonOperationSummary {
    try BrewMDMDaemonOperationSummary(
      presentationID: id,
      operation: operation,
      targetKind: .formula,
      targetIdentity: "homebrew/core/example",
      state: state,
      finishedAt: state == .running ? nil : 1_785_751_800
    )
  }

  private func catalogueEntry(
    identity: String,
    kind: CataloguePackageKindV1,
    selfInstallable: Bool,
    selfInstallUnavailableReason: String?
  ) -> CatalogueEntryV1 {
    CatalogueEntryV1(
      identity: identity,
      kind: kind,
      displayName: identity,
      description: nil,
      homepage: nil,
      availableVersion: "1.0",
      required: false,
      selfInstallable: selfInstallable,
      selfInstallUnavailableReason: selfInstallUnavailableReason
    )
  }
}

private struct StatusFixture: BrewMDMDaemonStatusRequesting {
  let snapshot: BrewMDMDaemonStatusSnapshot?

  func status() async throws -> BrewMDMDaemonStatusSnapshot {
    guard let snapshot else { throw BrewMDMDaemonStatusClientError.connectionUnavailable }
    return snapshot
  }
}

private actor SequencedStatusFixture: BrewMDMDaemonStatusRequesting {
  private var snapshots: [BrewMDMDaemonStatusSnapshot]

  init(snapshots: [BrewMDMDaemonStatusSnapshot]) {
    self.snapshots = snapshots
  }

  func status() async throws -> BrewMDMDaemonStatusSnapshot {
    guard !snapshots.isEmpty else {
      throw BrewMDMDaemonStatusClientError.connectionUnavailable
    }
    return snapshots.removeFirst()
  }
}
