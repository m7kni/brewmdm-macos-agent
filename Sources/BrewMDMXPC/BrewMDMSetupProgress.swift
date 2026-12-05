import BrewMDMProtocol
import Foundation

/// Display-only rows from the control plane's current setup read. No identifiers
/// or server reason text are exposed to the Companion.
public struct BrewMDMSetupProgress: Codable, Equatable, Sendable {
  public enum Task: String, Codable, CaseIterable, Sendable {
    case enrolment, agent, policy, software
  }

  public enum State: String, Codable, Sendable {
    case done, waiting, failed, expired, unknown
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

  public struct Software: Codable, Equatable, Sendable {
    public let name: String
    public let expectedVersion: String?
    public let observedVersion: String?
  }

  public struct Row: Codable, Equatable, Identifiable, Sendable {
    public let task: Task
    public let state: State
    public let nextStep: NextStep
    public let evidencedAt: Date?
    public let software: Software?

    public var id: Task { task }
  }

  public let readAt: Date
  public let tasks: [Row]

  static let archiveKey = "setupProgress"
  static let maximumArchiveBytes = DeviceAuthenticationV2Limits.authenticationIngressBytes

  /// Both the whole-second and fractional timestamp forms are emitted by the server.
  package static func decodeServerResponse(_ bytes: Data) throws -> Self {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .custom { decoder in
      let container = try decoder.singleValueContainer()
      let text = try container.decode(String.self)
      if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text) {
        return date
      }
      return try Date.ISO8601FormatStyle().parse(text)
    }
    return try decode(bytes, with: decoder)
  }

  static func decodeArchive(_ bytes: Data) throws -> Self {
    try decode(bytes, with: JSONDecoder())
  }

  private static func decode(_ bytes: Data, with decoder: JSONDecoder) throws -> Self {
    guard bytes.count <= maximumArchiveBytes else { throw BrewMDMDaemonStatusClientError.invalidReply }
    let progress = try decoder.decode(Self.self, from: bytes)
    guard progress.tasks.map(\.task) == Task.allCases,
      validDate(progress.readAt),
      progress.tasks.allSatisfy({ row in
        (row.evidencedAt.map(validDate) ?? true) && (row.software == nil || row.task == .software)
      })
    else { throw BrewMDMDaemonStatusClientError.invalidReply }
    return progress
  }

  private static func validDate(_ date: Date) -> Bool {
    let seconds = date.timeIntervalSince1970
    return seconds > 0 && seconds <= Double(DeviceEnrollmentCommitmentV1Limits.maximumUnixSeconds)
  }
}

package protocol BrewMDMSetupProgressRequesting: Sendable {
  func setupProgress() async throws -> BrewMDMSetupProgress?
}

extension BrewMDMDaemonStatusState {
  package var canReadSetupProgress: Bool { self == .enrolled || self == .enrolledNotConverging }
}
