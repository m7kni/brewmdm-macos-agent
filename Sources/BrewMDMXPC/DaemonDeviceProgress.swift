import BrewMDMProtocol
import Foundation

/// Display-only data for the enrolled Mac. The daemon must get it from the
/// current device's authorised view, never from a companion-supplied selector.
public struct BrewMDMDaemonDeviceProgress: Codable, Equatable, Sendable {
  static let archiveKey = "deviceProgress"
  static let maximumArchiveBytes = 32_768
  package static let maximumPendingApps = 16

  public let setup: BrewMDMSetupProgress?
  public let pendingApps: [BrewMDMPendingApp]

  public init(setup: BrewMDMSetupProgress? = nil, pendingApps: [BrewMDMPendingApp] = []) {
    self.setup = setup
    self.pendingApps = pendingApps
  }

  var isValid: Bool {
    (setup != nil || !pendingApps.isEmpty)
      && (setup?.isValid ?? true)
      && pendingApps.count <= Self.maximumPendingApps
      && Set(pendingApps.map(\.id)).count == pendingApps.count
      && pendingApps.allSatisfy(\.isValid)
  }
}

public struct BrewMDMSetupProgress: Codable, Equatable, Sendable {
  public enum Task: String, Codable, CaseIterable, Sendable {
    case enrolment, agent, policy, software
  }

  public enum State: String, Codable, Sendable {
    case done, waiting, failed, expired
    case noContact = "no-contact"
    case notRequired = "not-required"
  }

  public enum NextStep: String, Codable, Sendable {
    case none, wait
    case finishSetupAssistant = "finish-setup-assistant"
    case reEnrol = "re-enrol"
    case checkConnection = "check-connection"
    case checkAgent = "check-agent"
    case reviewMatch = "review-match"
    case sendAgentPackage = "send-agent-package"
    case reviewAgentPackage = "review-agent-package"
    case approveAgent = "approve-agent"
    case reviewConfiguration = "review-configuration"
    case reviewPolicy = "review-policy"
    case requestInventory = "request-inventory"
    case reviewDelivery = "review-delivery"
    case reviewCatalogue = "review-catalogue"
  }

  public struct Row: Codable, Equatable, Identifiable, Sendable {
    public let task: Task
    public let state: State
    public let nextStep: NextStep

    public var id: Task { task }

    public init(task: Task, state: State, nextStep: NextStep) {
      self.task = task
      self.state = state
      self.nextStep = nextStep
    }
  }

  public let tasks: [Row]
  /// Server read time, never the time the daemon or companion last polled.
  public let readAt: UInt64
  public let isCached: Bool

  public init(tasks: [Row], readAt: UInt64, isCached: Bool) {
    self.tasks = tasks
    self.readAt = readAt
    self.isCached = isCached
  }

  public var cachedReadAt: Date? {
    isCached ? Date(timeIntervalSince1970: TimeInterval(readAt)) : nil
  }

  var isValid: Bool {
    tasks.count == Task.allCases.count && tasks.map(\.task) == Task.allCases
      && readAt > 0 && readAt <= DeviceEnrollmentCommitmentV1Limits.maximumUnixSeconds
  }
}

/// One current pending title. The observation supplied here must already be
/// time-valid and device-bound. A reassignment gets a new opaque identifier.
public struct BrewMDMPendingApp: Codable, Equatable, Identifiable, Sendable {
  public enum RunningState: String, Codable, Sendable {
    case running, unknown
    case notRunning = "not-running"
  }

  public struct Observation: Sendable {
    public let assignment: UUID
    public let runningState: RunningState

    public init(assignment: UUID, runningState: RunningState) {
      self.assignment = assignment
      self.runningState = runningState
    }
  }

  public let id: UUID
  public let title: String
  public let updateVersion: String
  public let deadline: UInt64?
  public let runningState: RunningState

  public init(
    assignment: UUID, title: String, updateVersion: String, deadline: UInt64?,
    observation: Observation?
  ) {
    id = assignment
    self.title = title
    self.updateVersion = updateVersion
    self.deadline = deadline
    runningState = observation.flatMap { $0.assignment == assignment ? $0.runningState : nil }
      ?? .unknown
  }

  var isValid: Bool {
    Self.validLabel(title, maximumBytes: 160)
      && Self.validLabel(updateVersion, maximumBytes: 96)
      && (deadline.map { $0 > 0 && $0 <= DeviceEnrollmentCommitmentV1Limits.maximumUnixSeconds } ?? true)
  }

  private static func validLabel(_ text: String, maximumBytes: Int) -> Bool {
    !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf8.count <= maximumBytes
      && !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
  }
}
