import BrewMDMProtocol
import BrewMDMXPC
import Foundation
import Testing

@testable import BrewMDMApp

@Suite("BrewMDM native presentation matrix")
struct BrewMDMNativePresentationTests {
  @Test("maps running operations to honest menu-bar words without inventing upgrade copy")
  func mapsRunningOperationMenuBarState() throws {
    for (operation, expectedWord) in [
      (HomebrewPolicyOperationV1.install, "Installing"),
      (.uninstall, "Removing"),
      (.upgrade, nil),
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
          detail: "Compliant with every policy that applies to it.",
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
    #expect(value.contains("snapshotState: enrolled-not-converging"))
    #expect(value.contains("blockingReason: policy-authority-changed"))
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

  private func runningOperation(
    _ operation: HomebrewPolicyOperationV1,
    target: String = "homebrew/core/example"
  ) throws -> BrewMDMDaemonOperationSummary {
    try BrewMDMDaemonOperationSummary(
      operationID: UUID(),
      operation: operation,
      targetKind: operation == .uninstall ? .cask : .formula,
      targetIdentity: target,
      state: .running,
      finishedAt: nil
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
