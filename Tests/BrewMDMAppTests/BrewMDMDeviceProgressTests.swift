import BrewMDMXPC
import Foundation
import Testing

@testable import BrewMDMApp

@Suite("Companion device progress")
struct BrewMDMDeviceProgressTests {
  @Test("Read-only status carries the server's setup states and the cache age")
  @MainActor
  func displaysSetupProgress() async throws {
    let setup = BrewMDMSetupProgress(
      tasks: [
        .init(task: .enrolment, state: .done, nextStep: .none),
        .init(task: .agent, state: .waiting, nextStep: .wait),
        .init(task: .policy, state: .failed, nextStep: .reviewConfiguration),
        .init(task: .software, state: .notRequired, nextStep: .none),
      ],
      readAt: 1_000,
      isCached: true
    )
    let snapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: nil, compliance: .notEvaluated,
      activeOperation: nil, recentOperation: nil, deviceProgress: .init(setup: setup)
    )
    let wireSnapshot = try roundTrip(snapshot)
    let client = ProgressStatusClient(snapshot: wireSnapshot)
    let model = BrewMDMStatusViewModel(
      client: client,
      now: { Date(timeIntervalSince1970: 1_060) },
      installedAgentVersion: { nil }
    )
    await model.refresh()

    let presentation = try #require(model.setupProgress)
    #expect(presentation.tasks.map(\.state) == [.done, .waiting, .failed, .notRequired])
    #expect(presentation.tasks.first { $0.task == .policy }?.nextStep == .reviewConfiguration)
    #expect(presentation.cachedReadAt == Date(timeIntervalSince1970: 1_000))

    await client.replace(with: nil)
    await model.refresh()
    #expect(model.isSnapshotStale)
    #expect(model.setupProgress == nil)

    await client.replace(with: BrewMDMDaemonStatusSnapshot(state: .enrolled))
    await model.refresh()
    #expect(model.setupProgress == nil)
  }

  @Test("Pending rows retain current assignment details and never reuse an old result")
  @MainActor
  func displaysPendingApps() async throws {
    let rows: [BrewMDMPendingApp] = [
      pendingApp("Running", result: .running),
      pendingApp("Closed", result: .notRunning),
      pendingApp("Unknown", result: .unknown),
      pendingApp("Reassigned", result: .notRunning, from: UUID()),
    ]
    let snapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: nil, compliance: .notEvaluated,
      activeOperation: nil, recentOperation: nil, deviceProgress: .init(pendingApps: rows)
    )
    let wireSnapshot = try roundTrip(snapshot)
    let client = ProgressStatusClient(snapshot: wireSnapshot)
    let model = BrewMDMStatusViewModel(client: client, installedAgentVersion: { nil })
    await model.refresh()

    #expect(model.pendingApps.map(\.title) == ["Running", "Closed", "Unknown", "Reassigned"])
    #expect(model.pendingApps.map(\.runningState) == [.running, .notRunning, .unknown, .unknown])
    #expect(model.pendingApps.last?.updateVersion == "2.0")
    #expect(model.pendingApps.last?.deadline == 2_000)

    await client.replace(with: BrewMDMDaemonStatusSnapshot(state: .enrolled))
    await model.refresh()
    #expect(model.pendingApps.isEmpty)
  }

  @Test("Status rejects duplicate pending assignments and progress before enrolment")
  func rejectsInvalidProgress() {
    let pending = pendingApp("Current", result: .unknown)
    #expect(throws: BrewMDMDaemonStatusError.invalidSnapshot) {
      try BrewMDMDaemonStatusSnapshot.enrolled(
        lastCheckInAt: nil, compliance: .notEvaluated,
        activeOperation: nil, recentOperation: nil,
        deviceProgress: .init(pendingApps: [pending, pending])
      )
    }
    #expect(throws: BrewMDMDaemonStatusError.invalidSnapshot) {
      try BrewMDMDaemonStatusSnapshot.status(
        state: .starting, lastCheckInAt: nil, compliance: .notEvaluated,
        activeOperation: nil, recentOperation: nil,
        deviceProgress: .init(pendingApps: [pending])
      )
    }
  }

  private func pendingApp(
    _ title: String, result: BrewMDMPendingApp.RunningState, from source: UUID? = nil
  ) -> BrewMDMPendingApp {
    let assignment = UUID()
    return BrewMDMPendingApp(
      assignment: assignment, title: title, updateVersion: "2.0", deadline: 2_000,
      observation: .init(assignment: source ?? assignment, runningState: result)
    )
  }

  private func roundTrip(_ snapshot: BrewMDMDaemonStatusSnapshot) throws -> BrewMDMDaemonStatusSnapshot {
    let reply = BrewMDMDaemonStatusXPCReply(requestIdentifier: UUID(), snapshot: snapshot)
    let data = try NSKeyedArchiver.archivedData(withRootObject: reply, requiringSecureCoding: true)
    let decoded = try NSKeyedUnarchiver.unarchivedObject(ofClass: BrewMDMDaemonStatusXPCReply.self, from: data)
    let requiredReply = try #require(decoded)
    return requiredReply.snapshot
  }
}

private actor ProgressStatusClient: BrewMDMDaemonStatusRequesting {
  private var snapshot: BrewMDMDaemonStatusSnapshot?

  init(snapshot: BrewMDMDaemonStatusSnapshot) {
    self.snapshot = snapshot
  }

  func status() async throws -> BrewMDMDaemonStatusSnapshot {
    guard let snapshot else { throw BrewMDMDaemonStatusClientError.connectionUnavailable }
    return snapshot
  }

  func replace(with snapshot: BrewMDMDaemonStatusSnapshot?) {
    self.snapshot = snapshot
  }
}
