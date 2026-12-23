import BrewMDMXPC
import Darwin
import Foundation

/// The supported form of `brew bundle` (macos-agent #687): `install`, or
/// `upgrade`, from one Brewfile.
public struct BrewMDMBrewBundleOptions: Equatable, Sendable {
  public var file: String?
  public var global = false
  /// `nil` follows `HOMEBREW_BUNDLE_NO_UPGRADE`, as native Homebrew does.
  public var upgrade: Bool?

  /// `nil` when the arguments ask for anything else `brew bundle` can do.
  init?(_ arguments: [String]) {
    var rest = arguments[...]
    if rest.first == "install" {
      rest = rest.dropFirst()
    } else if rest.first == "upgrade" {
      upgrade = true
      rest = rest.dropFirst()
    }
    while let argument = rest.popFirst() {
      switch argument {
      case "--file":
        guard let value = rest.popFirst() else { return nil }
        file = value
      case "-g", "--global": global = true
      case "--upgrade": upgrade = true
      case "--no-upgrade": upgrade = false
      case "-v", "--verbose", "-q", "--quiet": continue
      default:
        guard argument.hasPrefix("--file=") else { return nil }
        file = String(argument.dropFirst("--file=".count))
      }
    }
  }

  /// Where native Homebrew would look for this Brewfile.
  func path(environment: [String: String]) -> String {
    if let file { return file }
    guard global else { return environment["HOMEBREW_BUNDLE_FILE"] ?? "Brewfile" }
    if let named = environment["HOMEBREW_BUNDLE_FILE_GLOBAL"] { return named }
    if let config = environment["XDG_CONFIG_HOME"] { return config + "/homebrew/Brewfile" }
    let home = environment["HOME"] ?? NSHomeDirectory()
    let nested = home + "/.homebrew/Brewfile"
    return FileManager.default.fileExists(atPath: nested) ? nested : home + "/.Brewfile"
  }
}

/// A Brewfile is Ruby, and this never evaluates it. The read accepts comments,
/// blank lines and the exact entry shapes below, and stops at the first line
/// that is anything else, because that line may decide whether a later one runs.
enum BrewMDMBrewfile {
  struct Entry: Equatable {
    let type: String
    let name: String
    /// Option keys written after the name, such as `restart_service:` or `:args =>`.
    let options: [String]
  }

  enum Item: Equatable {
    case entry(Entry)
    case skipped(String)
  }

  /// `type "name", key: value` or `type("name", key: value)`, where every value is
  /// a literal. A line may end only after a comma or an opening bracket, or
  /// before a closing one. Those are the places where Ruby must read on.
  private enum Pattern {
    static let types = "tap|brew|cask|mas|vscode|go|cargo|uv|flatpak|krew|npm|winget"
    static let lineEnd = #"[ \t]*(?:#[^\n]*|\r)?(?:\n|\z)"#
    static let gap = #"(?:[ \t]*(?:#[^\n]*|\r)?\n)*+[ \t]*"#
    /// No escapes and no `#`, so nothing is interpolated.
    static let string = ##"(?:"[^"\\#\r\n]*"|'[^'\\\r\n]*')"##
    static let scalar = #"(?:true|false|[0-9]+|:[a-z_]+|\#(string))"#
    static let array = list("[", of: scalar, "]")
    static let hash = list("{", of: key + "(?:\(scalar)|\(array))", "}")
    static let key = #"(?:[a-z_]+:(?!:)|:[a-z_]+[ \t]*=>)[ \t]*"#
    static let option = #"[ \t]*,\#(gap)(\#(key))(?:\#(scalar)|\#(array)|\#(hash))"#
    static let arguments = #"(\#(string))([ \t]*,\#(gap)\#(string))?((?:\#(option))*)"#

    static let ignored = #"\#(lineEnd)|=begin(?:[ \t\r][^\n]*)?\n(?:(?!=end(?:\s|\z))[^\n]*\n)*+=end(?:[ \t\r][^\n]*)?(?:\n|\z)"#
    static let bare = #"[ \t]*(\#(types))[ \t]+\#(arguments)\#(lineEnd)"#
    static let call = #"[ \t]*(\#(types))\(\#(gap)\#(arguments)[ \t]*,?\#(gap)\)\#(lineEnd)"#

    private static func list(_ open: String, of element: String, _ close: String) -> String {
      #"\\#(open)\#(gap)(?:\#(element)(?:[ \t]*,\#(gap)\#(element))*[ \t]*,?\#(gap))?\\#(close)"#
    }
  }

  static func parse(_ text: String) -> [Item] {
    let source = NSString(string: text)
    let ignored = expression(Pattern.ignored)
    let entries = [Pattern.bare, Pattern.call].compactMap(expression)
    let option = expression(Pattern.option)
    var items: [Item] = []
    var offset = 0
    var line = 1
    while offset < source.length {
      let rest = NSRange(location: offset, length: source.length - offset)
      let read: NSRange
      if let match = ignored?.firstMatch(in: text, options: .anchored, range: rest) {
        read = match.range
      } else if let match = entries.lazy.compactMap({ $0.firstMatch(in: text, options: .anchored, range: rest) }).first,
        let found = entry(match, option: option, in: source) {
        items.append(.entry(found))
        read = match.range
      } else {
        items.append(.skipped("Skipped everything from line \(line): its Ruby cannot be followed without running it."))
        break
      }
      line += source.substring(with: read).utf16.filter { $0 == 0x0A }.count
      offset = NSMaxRange(read)
    }
    return items
  }

  private static func expression(_ pattern: String) -> NSRegularExpression? {
    try? NSRegularExpression(pattern: pattern)
  }

  private static func entry(_ match: NSTextCheckingResult, option: NSRegularExpression?, in source: NSString) -> Entry? {
    let type = source.substring(with: match.range(at: 1))
    // Only a tap takes a second name: the address to clone from.
    guard let option, type == "tap" || match.range(at: 3).location == NSNotFound else { return nil }
    let quoted = source.substring(with: match.range(at: 2))
    let options = option.matches(in: source as String, options: .anchored, range: match.range(at: 4)).map { found in
      source.substring(with: found.range(at: 1)).filter { $0.isLetter || $0 == "_" }
    }
    return Entry(type: type, name: String(quoted.dropFirst().dropLast()), options: options)
  }
}

extension BrewMDMLocalBrewCLI {
  private static let maximumBrewfileBytes = 1024 * 1024

  /// Installs each formula through the same request as `brew install`. An
  /// entry that is refused is named and the rest still run; an outcome that
  /// would refuse every later entry stops the command.
  func bundle(_ options: BrewMDMBrewBundleOptions) async -> BrewMDMEnrollmentStatusCLIResult {
    guard let text = Self.brewfile(at: options.path(environment: environment)) else {
      return BrewMDMEnrollmentStatusCLIResult(
        standardOutput: BrewMDMLocalBrewCommand.managedPrefix
          + " No Brewfile could be read. Run this from the folder that holds it, or use --file=<path>.\n",
        exitStatus: EXIT_FAILURE
      )
    }
    let items = BrewMDMBrewfile.parse(text)
    let types = Set(items.compactMap { item -> String? in
      guard case .entry(let entry) = item else { return nil }
      return entry.type
    })
    let upgrade = options.upgrade ?? (environment["HOMEBREW_BUNDLE_NO_UPGRADE"] == nil)
    var installed = BrewBundleInstalled()
    if types.contains("brew") {
      switch await names(.list, ["--formula", "--full-name"]) {
      case .success(let found): installed.formulae = found
      case .failure(let refusal): return refusal.result
      }
      if upgrade {
        switch await names(.outdated, ["--formula", "--quiet"]) {
        case .success(let found): installed.outdated = found
        case .failure(let refusal): return refusal.result
        }
      }
    }
    if types.contains("cask") {
      switch await names(.list, ["--cask", "--full-name"]) {
      case .success(let found): installed.casks = found
      case .failure(let refusal): return refusal.result
      }
    }
    return await apply(items, installed: installed, upgrade: upgrade)
  }

  private func apply(
    _ items: [BrewMDMBrewfile.Item],
    installed: BrewBundleInstalled,
    upgrade: Bool
  ) async -> BrewMDMEnrollmentStatusCLIResult {
    var installed = installed
    var changed = false
    var output = ""
    var failures = 0
    for item in items {
      switch item {
      case .skipped(let reason):
        output += reason + "\n"
      case .entry(let entry):
        // An earlier step may have installed or upgraded this formula as a
        // dependency; upgrading it again would be refused as not outdated.
        if changed, entry.type == "brew" {
          await refresh(&installed, upgrade: upgrade)
          changed = false
        }
        let step = Self.step(for: entry, installed: installed)
        switch step {
        case .report(let line):
          output += line
        case .refuse(let reason):
          failures += 1
          output += "\(entry.name): \(BrewMDMLocalBrewCommand.managedPrefix) \(reason)\n"
        case .send(let request):
          let outcome = (try? await client.localHomebrew(request)) ?? .unavailable
          changed = true
          let message = BrewMDMLocalBrewCommand.message(for: outcome, request: request)
          guard outcome != .succeeded, outcome != .alreadyCurrent else {
            output += message
            if !entry.options.isEmpty {
              output += "\(entry.name): \(entry.options.joined(separator: ", ")) not applied.\n"
            }
            continue
          }
          failures += 1
          output += "\(entry.name): \(message)"
          let entryOnly: [BrewMDMLocalHomebrewOutcome] = [.refusedByPolicy, .refusedByPackageMirror, .notInstalled, .failed]
          guard entryOnly.contains(outcome) else {
            output += "brew bundle stopped. The remaining entries were not attempted.\n"
            return BrewMDMEnrollmentStatusCLIResult(standardOutput: output, exitStatus: EXIT_FAILURE)
          }
        }
      }
    }
    output += failures == 0 ? "brew bundle complete.\n" : "brew bundle finished; entries not installed: \(failures).\n"
    return BrewMDMEnrollmentStatusCLIResult(standardOutput: output, exitStatus: failures == 0 ? EXIT_SUCCESS : EXIT_FAILURE)
  }

  /// A read that fails keeps the earlier answer: the daemon still decides each
  /// request on the state it finds.
  private func refresh(_ installed: inout BrewBundleInstalled, upgrade: Bool) async {
    if case .success(let found) = await names(.list, ["--formula", "--full-name"]) { installed.formulae = found }
    if upgrade, case .success(let found) = await names(.outdated, ["--formula", "--quiet"]) { installed.outdated = found }
  }

  private enum BundleStep {
    case send(BrewMDMLocalHomebrewRequest)
    case report(String)
    case refuse(String)
  }

  private static func step(for entry: BrewMDMBrewfile.Entry, installed: BrewBundleInstalled) -> BundleStep {
    var name = entry.name
    for core in ["homebrew/core/", "homebrew/cask/"] where name.hasPrefix(core) {
      name = String(name.dropFirst(core.count))
    }
    switch entry.type {
    case "brew":
      // Build arguments would install something other than what was asked for.
      guard !entry.options.contains("args") else { return .refuse("Install options (args) are not available here.") }
      let present = installed.formulae.contains(name)
      if present, !installed.outdated.contains(name) { return .report("Using \(name)\n") }
      guard let request = BrewMDMLocalHomebrewRequest(action: present ? .upgrade : .install, operand: name) else {
        return .refuse("That is not a package name BrewMDM can manage.")
      }
      return .send(request)
    case "cask":
      if installed.casks.contains(name) { return .report("Using \(name)\n") }
      return .refuse("Apps (casks) cannot be installed from the command line on this Mac."
        + " Ask your administrator, or use the BrewMDM app's catalogue.")
    case "tap":
      return .report("Skipped tap \"\(entry.name)\": your administrator manages taps.\n")
    default:
      return .report("Skipped \(entry.type) \"\(entry.name)\": this entry type is not supported here.\n")
    }
  }

  private struct BundleReadRefusal: Error {
    let result: BrewMDMEnrollmentStatusCLIResult
  }

  private func names(
    _ verb: BrewMDMLocalHomebrewRead.Verb,
    _ operands: [String]
  ) async -> Result<Set<String>, BundleReadRefusal> {
    var outcome = BrewMDMLocalHomebrewOutcome.failed
    let reader = client as? any BrewMDMDaemonLocalHomebrewReadRequesting
    if let read = BrewMDMLocalHomebrewRead(verb: verb, operands: operands) {
      switch (try? await reader?.localHomebrewRead(read)) ?? .refused(.unavailable) {
      case .answered(let output, EXIT_SUCCESS):
        if let text = String(bytes: output, encoding: .utf8) {
          return .success(Set(text.split(whereSeparator: \.isWhitespace).map(String.init)))
        }
      case .answered:
        break
      case .refused(let refusal):
        outcome = refusal
      }
    }
    return .failure(BundleReadRefusal(result: BrewMDMEnrollmentStatusCLIResult(
      standardOutput: BrewMDMLocalBrewCommand.readFailure(outcome, verb: verb), exitStatus: EXIT_FAILURE
    )))
  }

  private static func brewfile(at path: String) -> String? {
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue,
      let handle = FileHandle(forReadingAtPath: path)
    else { return nil }
    defer { try? handle.close() }
    guard let data = try? handle.read(upToCount: maximumBrewfileBytes + 1) ?? Data(),
      data.count <= maximumBrewfileBytes
    else { return nil }
    return String(bytes: data, encoding: .utf8)
  }
}

private struct BrewBundleInstalled {
  var formulae: Set<String> = []
  var outdated: Set<String> = []
  var casks: Set<String> = []
}
