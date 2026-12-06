/// The daemon's local observation of Apple's standalone tools, not the tools bundled in Xcode.
public struct BrewMDMCommandLineToolsStatus: Equatable, Sendable {
  public enum State: String, Sendable {
    case installed
    case notInstalled = "not-installed"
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
