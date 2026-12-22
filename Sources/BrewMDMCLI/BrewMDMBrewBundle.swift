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

/// A Brewfile is Ruby, and this never evaluates it: only an entry written as a
/// plain literal outside any block or condition is read. Everything else that
/// could install something is named and skipped.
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

  private static let stops: Set<String> = ["return", "exit", "abort", "raise", "next", "break"]

  static func parse(_ text: String) -> [Item] {
    var items: [Item] = []
    var depth = 0
    reading: for statement in statements(text) {
      let code = statement.code
      let word = String(code.prefix { $0.isLetter || $0 == "_" })
      switch shape(of: code) {
      case .opens:
        depth += 1
        continue
      case .closes where depth > 0:
        depth -= 1
        continue
      case .closes, .unknown:
        items.append(.skipped("Skipped everything from line \(statement.line): its Ruby cannot be followed without running it."))
        break reading
      case .plain:
        break
      }
      if stops.contains(word) {
        items.append(.skipped("Skipped everything from line \(statement.line): the Brewfile may stop there."))
        break
      }
      let parsed = entry(code)
      if depth > 0 {
        if let parsed {
          items.append(.skipped("Skipped \(parsed.type) \"\(parsed.name)\": it is inside a Ruby block, which is not evaluated."))
        }
        continue
      }
      if let parsed {
        items.append(.entry(parsed))
      } else if !["else", "elsif", "when"].contains(word) {
        items.append(.skipped("Skipped line \(statement.line): it is not a plain Brewfile entry."))
      }
    }
    return items
  }

  /// What a statement does to Ruby block nesting. `unknown` covers every form
  /// whose nesting cannot be told from the line, so that nothing after it is
  /// taken to be outside a condition.
  private enum Shape {
    case plain, opens, closes, unknown
  }

  private static func shape(of code: String) -> Shape {
    let bare = withoutClosedWordLists(withoutStrings(code))
    if continuesBeyondLine(bare) { return .unknown }
    // These four also follow a statement as a condition, which opens nothing.
    let conditionals = count(
      bare, "(\\A|[=;(\\[{|&,:<>+*/-]|\\b(and|or|not|then|else|do))\\s*(?<![.:\\w])(if|unless|while|until|for)(?![\\w:?!])"
    )
    let blocks = count(bare, "(?<![.:\\w$@])(begin|case|def|class|module)(?![\\w:?!])")
    var dos = count(bare, "(?<![.:\\w$@])do(?![\\w:?!])")
    // `while x do` is one block, not two.
    if matches(bare, "\\A(while|until|for)\\b") { dos = max(0, dos - 1) }
    let opens = conditionals + blocks + dos
    let ends = count(bare, "(?<![.:\\w$@])end(?![\\w:?!])")
    if opens == 0, ends == 0 { return .plain }
    if code == "end" { return .closes }
    if opens == 1, ends == 0, !bare.contains(";"), dos == 0 || matches(bare, "\\bdo(\\s*\\|[^|]*\\|)?$") {
      return .opens
    }
    // A block that closes on its own line.
    return opens == ends && !bare.hasPrefix("end") && matches(bare, "\\bend$") ? .plain : .unknown
  }

  /// `%w[a b]` and the like, closed and holding only plain words, cannot reach
  /// a later line. Any other percent literal is left for `continuesBeyondLine`.
  private static func withoutClosedWordLists(_ bare: String) -> String {
    let words = "[\\w\\s.@/+:\\-]*"
    return bare.replacingOccurrences(
      of: "%[wWiIqQ]?(\\[\(words)\\]|\\(\(words)\\)|\\{\(words)\\})", with: "[]", options: .regularExpression
    )
  }

  /// A literal that may run onto later lines would have its contents read as
  /// entries. A heredoc, any percent literal not removed above, an unfinished
  /// string, backtick or regular expression and a continuation backslash all
  /// count, as does any line that only looks like one.
  private static func continuesBeyondLine(_ bare: String) -> Bool {
    let rest = bare.replacingOccurrences(of: "\"\"", with: "")
    return rest.contains("<<") || rest.contains("%") || rest.contains("\"") || rest.contains("'") || rest.hasSuffix("\\")
      || !rest.filter({ $0 == "`" }).count.isMultiple(of: 2)
      || !rest.filter({ $0 == "/" }).count.isMultiple(of: 2)
  }

  private static func count(_ value: String, _ pattern: String) -> Int {
    guard let expression = try? NSRegularExpression(pattern: pattern) else { return 0 }
    return expression.numberOfMatches(in: value, range: NSRange(value.startIndex..., in: value))
  }

  private struct Statement {
    let line: Int
    var code: String
  }

  /// Lines without comments, with a trailing comma or an open bracket joined
  /// to what follows.
  private static func statements(_ text: String) -> [Statement] {
    var result: [Statement] = []
    var pending: Statement?
    var inComment = false
    // Swift reads CR LF as one character, so split on either form.
    for (index, raw) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
      if inComment {
        inComment = !raw.hasPrefix("=end")
        continue
      }
      if raw.hasPrefix("=begin") {
        inComment = true
        continue
      }
      if raw == "__END__" { break }
      let line = withoutComment(raw).trimmingCharacters(in: .whitespacesAndNewlines)
      guard !line.isEmpty else { continue }
      var statement = pending ?? Statement(line: index + 1, code: "")
      statement.code += statement.code.isEmpty ? line : " " + line
      let bare = withoutStrings(statement.code)
      let open = bare.filter { "([{".contains($0) }.count - bare.filter { ")]}".contains($0) }.count
      if open > 0 || statement.code.hasSuffix(",") {
        pending = statement
      } else {
        result.append(statement)
        pending = nil
      }
    }
    if let pending { result.append(pending) }
    return result
  }

  private static func withoutComment(_ line: Substring) -> String {
    var quote: Character?
    var escaped = false
    var kept = ""
    for character in line {
      if let open = quote {
        if !escaped, character == open { quote = nil }
        escaped = !escaped && character == "\\"
      } else if character == "#" {
        break
      } else if character == "\"" || character == "'" {
        quote = character
      }
      kept.append(character)
    }
    return kept
  }

  private static func withoutStrings(_ code: String) -> String {
    code.replacingOccurrences(of: "\"(\\\\.|[^\"\\\\])*\"|'(\\\\.|[^'\\\\])*'", with: "\"\"", options: .regularExpression)
  }

  private static func entry(_ code: String) -> Entry? {
    let pattern = "\\A([a-z_]+)(?:\\s+|\\s*\\(\\s*)(?:\"([^\"\\\\#]*)\"|'([^'\\\\]*)')\\s*\\)?\\s*(,.*)?\\z"
    guard let expression = try? NSRegularExpression(pattern: pattern),
      let match = expression.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)),
      let type = Range(match.range(at: 1), in: code),
      let name = Range(match.range(at: 2), in: code) ?? Range(match.range(at: 3), in: code)
    else { return nil }
    let rest = Range(match.range(at: 4), in: code).map { withoutStrings(String(code[$0])) } ?? ""
    // A trailing condition or second statement changes what the line means.
    guard !matches(rest, "\\b(if|unless|while|until|and|or)\\b(?!:)|;|&&|\\|\\|") else { return nil }
    let written = arguments(rest)
    let options = written.compactMap(optionKey)
    // A formula is only installed when every option can be named: an unread
    // one could be `args` under another spelling.
    guard String(code[type]) != "brew" || options.count == written.count else { return nil }
    return Entry(type: String(code[type]), name: String(code[name]), options: options)
  }

  /// The comma-separated arguments outside any bracket.
  private static func arguments(_ rest: String) -> [String] {
    var parts = [""]
    var depth = 0
    for character in rest {
      if "([{".contains(character) { depth += 1 }
      if ")]}".contains(character) { depth -= 1 }
      if character == ",", depth == 0 {
        parts.append("")
      } else {
        parts[parts.count - 1].append(character)
      }
    }
    return parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
  }

  /// The key of `key: value` or `:key => value`, and nothing for any other form.
  private static func optionKey(_ argument: String) -> String? {
    guard let match = argument.range(of: "\\A([a-z_]+:(?!:)|:[a-z_]+\\s*=>)", options: .regularExpression) else { return nil }
    return String(argument[match].filter { $0.isLetter || $0 == "_" })
  }

  private static func matches(_ value: String, _ pattern: String) -> Bool {
    value.range(of: pattern, options: .regularExpression) != nil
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
          guard outcome != .succeeded else {
            output += message
            if !entry.options.isEmpty {
              output += "\(entry.name): \(entry.options.joined(separator: ", ")) not applied.\n"
            }
            continue
          }
          failures += 1
          output += "\(entry.name): \(message)"
          guard outcome == .refusedByPolicy || outcome == .failed else {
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
