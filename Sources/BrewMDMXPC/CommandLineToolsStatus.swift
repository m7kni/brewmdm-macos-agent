import Foundation

/// The daemon's local observation of Apple's standalone tools, not the tools bundled in Xcode.
public struct BrewMDMCommandLineToolsStatus: Equatable, Sendable {
  public enum State: String, Sendable {
    case installed
    case notInstalled = "not-installed"
    case incomplete
    case undetermined
  }

  public let state: State
  public let version: String?
  /// The system install location. Never a path supplied by a caller or package receipt.
  public var path: String? { state == .installed ? "/Library/Developer/CommandLineTools" : nil }

  public init?(state: State, version: String?) {
    if let version {
      guard state == .installed, !version.isEmpty, version.utf8.count <= 64,
        version.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
          !$0.isEmpty && $0.utf8.allSatisfy { (0x30...0x39).contains($0) }
        })
      else { return nil }
    }
    self.state = state
    self.version = version
  }
}

/// The tools-only status reply. No snapshot, log, policy revision or caller-supplied path.
public final class BrewMDMCommandLineToolsXPCReply: NSObject, NSSecureCoding {
  public static let supportsSecureCoding = true
  public let requestIdentifier: UUID
  public let observation: BrewMDMCommandLineToolsStatus?

  init(requestIdentifier: UUID, observation: BrewMDMCommandLineToolsStatus?) {
    self.requestIdentifier = requestIdentifier
    self.observation = observation
  }

  public required init?(coder: NSCoder) {
    guard let identifier = coder.decodeObject(of: NSUUID.self, forKey: "requestIdentifier") as UUID?
    else { return nil }
    requestIdentifier = identifier
    if coder.containsValue(forKey: "state") {
      guard let raw = coder.decodeObject(of: NSString.self, forKey: "state") as String?,
        let state = BrewMDMCommandLineToolsStatus.State(rawValue: raw)
      else { return nil }
      let version: String?
      if coder.containsValue(forKey: "version") {
        guard let rawVersion = coder.decodeObject(of: NSString.self, forKey: "version") as String?
        else { return nil }
        version = rawVersion
      } else {
        version = nil
      }
      guard let decoded = BrewMDMCommandLineToolsStatus(state: state, version: version)
      else { return nil }
      observation = decoded
    } else {
      guard !coder.containsValue(forKey: "version") else { return nil }
      observation = nil
    }
  }

  public func encode(with coder: NSCoder) {
    coder.encode(requestIdentifier as NSUUID, forKey: "requestIdentifier")
    if let observation {
      coder.encode(observation.state.rawValue as NSString, forKey: "state")
      if let version = observation.version {
        coder.encode(version as NSString, forKey: "version")
      }
    }
  }

  func observation(for identifier: UUID) throws -> BrewMDMCommandLineToolsStatus? {
    guard requestIdentifier == identifier else {
      throw BrewMDMDaemonStatusClientError.replyMismatch
    }
    return observation
  }
}
