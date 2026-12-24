import Foundation

/// A signed-in user's read-only brew command that native Homebrew cannot run
/// on the managed prefix, because it takes a lock there (macos-agent #440).
/// The daemon runs it as the service account. The initialiser is the only way
/// in, and decoding uses it, so the verbs, options and names are closed: no
/// request can name a file, which Homebrew would load as Ruby.
public struct BrewMDMLocalHomebrewRead: Equatable, Sendable {
  public enum Verb: String, CaseIterable, Sendable {
    case outdated, info, search, desc, deps, uses, leaves, options, missing, list, vulns
    case tapInfo = "tap-info"
  }

  private enum Operand {
    case none, package, tap, text
  }

  private static let maximumArguments = 64
  private static let maximumArgumentBytes = 256
  private static let help: Set<String> = ["--help", "-h"]
  private static let kinds: Set<String> = ["--formula", "--formulae", "--cask", "--casks"]

  public let verb: Verb
  /// The user's options and names, in order, without the verb.
  public let operands: [String]

  /// The whole argv after the brew executable.
  public var arguments: [String] { [verb.rawValue] + operands }

  public init?(verb: Verb, operands: [String]) {
    guard operands.count <= Self.maximumArguments else { return nil }
    let flags = Self.flags(for: verb)
    let kind = Self.operand(for: verb, operands: operands)
    for value in operands {
      if value.hasPrefix("-") {
        guard flags.contains(value) else { return nil }
      } else {
        guard Self.isValid(value, as: kind) else { return nil }
      }
    }
    self.verb = verb
    self.operands = operands
  }

  private static func flags(for verb: Verb) -> Set<String> {
    let own: Set<String> = switch verb {
    case .outdated:
      kinds.union([
        "-q", "--quiet", "-v", "--verbose", "--json", "--json=v2", "-g", "--greedy", "--greedy-latest",
        "--greedy-auto-updates",
      ])
    case .info:
      kinds.union(["-v", "--verbose", "--json", "--json=v1", "--json=v2", "--installed", "--variations", "--sizes"])
    case .search:
      kinds.union(["--desc"])
    case .desc:
      kinds.union(["-s", "--search", "-n", "--name", "-d", "--description"])
    case .deps:
      kinds.union([
        "-n", "--topological", "-1", "--direct", "--union", "--full-name", "--include-implicit", "--include-build",
        "--include-optional", "--include-test", "--skip-recommended", "--include-requirements", "--tree", "--annotate",
        "--installed", "--missing", "--for-each",
      ])
    case .uses:
      kinds.union([
        "--recursive", "--installed", "--missing", "--include-implicit", "--include-build", "--include-test",
        "--include-optional", "--skip-recommended",
      ])
    case .leaves:
      ["-r", "--installed-on-request", "-p", "--installed-as-dependency"]
    case .options:
      ["--compact", "--installed"]
    case .missing:
      []
    case .list:
      kinds.union([
        "-1", "-l", "-r", "-t", "-v", "--verbose", "--versions", "--full-name", "--installed-on-request",
        "--no-installed-on-request", "--poured-from-bottle", "--built-from-source",
      ])
    case .vulns:
      ["-d", "--deps", "-j", "--json"]
    case .tapInfo:
      ["--installed", "--json", "--json=v1"]
    }
    return own.union(help)
  }

  private static func operand(for verb: Verb, operands: [String]) -> Operand {
    switch verb {
    case .outdated, .info, .deps, .uses, .options, .missing, .list, .vulns: .package
    case .search: .text
    // Without a search option, desc loads each operand as a package.
    case .desc: operands.allSatisfy({ !$0.hasPrefix("-") || kinds.contains($0) }) ? .package : .text
    case .tapInfo: .tap
    case .leaves: .none
    }
  }

  private static func isValid(_ value: String, as kind: Operand) -> Bool {
    guard !value.isEmpty, value.utf8.count <= maximumArgumentBytes else { return false }
    let name = "[A-Za-z0-9][A-Za-z0-9+_.@-]*"
    let tap = "[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9][A-Za-z0-9._-]*"
    switch kind {
    case .none:
      return false
    case .package:
      let isFile = [".rb", ".json", ".gz"].contains { value.lowercased().hasSuffix($0) }
      return !isFile && matches(value, "(\(tap)/)?\(name)")
    case .tap:
      return matches(value, tap)
    case .text:
      // Homebrew loads a search term shaped like a path, unless it is /regex/.
      let isRegex = value.utf8.count > 1 && value.utf8.first == 0x2F && value.utf8.last == 0x2F
      guard isRegex || !value.utf8.contains(0x2F) || isValid(value, as: .package) else { return false }
      return value.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7f }
    }
  }

  private static func matches(_ value: String, _ pattern: String) -> Bool {
    value.range(of: "\\A(?:\(pattern))\\z", options: .regularExpression) != nil
  }
}

/// Native standard output and exit status, or why there is none. Standard
/// error is never carried: that is where Homebrew prints its ownership advice.
public enum BrewMDMLocalHomebrewReadResult: Equatable, Sendable {
  case answered(output: Data, exitStatus: Int32)
  case refused(BrewMDMLocalHomebrewOutcome)
}

/// Runs one validated read as the service account.
public protocol BrewMDMDaemonLocalHomebrewReading: Sendable {
  func read(_ request: BrewMDMLocalHomebrewRead) async -> BrewMDMLocalHomebrewReadResult
}

public protocol BrewMDMDaemonLocalHomebrewReadRequesting: Sendable {
  func localHomebrewRead(_ request: BrewMDMLocalHomebrewRead) async throws -> BrewMDMLocalHomebrewReadResult
}

public final class BrewMDMDaemonLocalHomebrewReadXPCRequest: NSObject, NSSecureCoding {
  public static let supportsSecureCoding = true
  public let requestIdentifier: UUID
  public let request: BrewMDMLocalHomebrewRead

  public init(requestIdentifier: UUID, request: BrewMDMLocalHomebrewRead) {
    self.requestIdentifier = requestIdentifier
    self.request = request
  }

  public required init?(coder: NSCoder) {
    guard
      let identifier = coder.decodeObject(of: NSUUID.self, forKey: "requestIdentifier") as UUID?,
      let rawVerb = coder.decodeObject(of: NSString.self, forKey: "verb") as String?,
      let verb = BrewMDMLocalHomebrewRead.Verb(rawValue: rawVerb),
      let operands = coder.decodeObject(of: [NSArray.self, NSString.self], forKey: "operands") as? [String],
      let request = BrewMDMLocalHomebrewRead(verb: verb, operands: operands)
    else { return nil }
    requestIdentifier = identifier
    self.request = request
  }

  public func encode(with coder: NSCoder) {
    coder.encode(requestIdentifier as NSUUID, forKey: "requestIdentifier")
    coder.encode(request.verb.rawValue as NSString, forKey: "verb")
    coder.encode(request.operands as NSArray, forKey: "operands")
  }
}

public final class BrewMDMDaemonLocalHomebrewReadXPCReply: NSObject, NSSecureCoding {
  public static let supportsSecureCoding = true
  public let requestIdentifier: UUID
  public let result: BrewMDMLocalHomebrewReadResult

  public init(requestIdentifier: UUID, result: BrewMDMLocalHomebrewReadResult) {
    self.requestIdentifier = requestIdentifier
    self.result = result
  }

  public required init?(coder: NSCoder) {
    guard
      let identifier = coder.decodeObject(of: NSUUID.self, forKey: "requestIdentifier") as UUID?,
      let rawOutcome = coder.decodeObject(of: NSString.self, forKey: "outcome") as String?,
      let outcome = BrewMDMLocalHomebrewOutcome(rawValue: rawOutcome)
    else { return nil }
    if outcome == .succeeded {
      guard let output = coder.decodeObject(of: NSData.self, forKey: "output") as Data? else { return nil }
      result = .answered(output: output, exitStatus: coder.decodeInt32(forKey: "exitStatus"))
    } else {
      result = .refused(outcome)
    }
    requestIdentifier = identifier
  }

  public func encode(with coder: NSCoder) {
    coder.encode(requestIdentifier as NSUUID, forKey: "requestIdentifier")
    switch result {
    case .answered(let output, let exitStatus):
      coder.encode(BrewMDMLocalHomebrewOutcome.succeeded.rawValue as NSString, forKey: "outcome")
      coder.encode(output as NSData, forKey: "output")
      coder.encode(exitStatus, forKey: "exitStatus")
    case .refused(let outcome):
      coder.encode(outcome.rawValue as NSString, forKey: "outcome")
    }
  }
}
