import BrewMDMXPC
import Darwin
import Foundation

/// What the user's `brew` asked for, after the PATH launcher sent a mutating
/// subcommand here instead of to native Homebrew (macos-agent #440). The
/// launcher never lets these reach native Homebrew as the user: the prefix
/// belongs to the service account, so native Homebrew would only fail and
/// advise re-owning the prefix.
public enum BrewMDMLocalBrewPlan: Equatable, Sendable {
  case forward([BrewMDMLocalHomebrewRequest])
  case refuse(String)
}

public enum BrewMDMLocalBrewCommand {
  /// Every refusal and failure starts with this sentence. No message names
  /// the account, a path, native output or Homebrew's ownership advice.
  public static let managedPrefix = "This Homebrew prefix is managed by BrewMDM."

  private static let unavailableSubcommands: Set<String> = [
    "reinstall", "tap", "untap", "cleanup", "autoremove", "link", "ln", "unlink", "pin", "unpin",
    "migrate", "postinstall", "post_install", "fetch", "update-reset", "services",
  ]

  /// `arguments` are the user's own `brew` arguments, verb first.
  public static func plan(_ arguments: [String]) -> BrewMDMLocalBrewPlan {
    guard let verb = arguments.first else { return .refuse(usage) }
    let rest = Array(arguments.dropFirst())
    let flags = rest.filter { $0.hasPrefix("-") }
    let operands = rest.filter { !$0.hasPrefix("-") }
    switch verb {
    case "update", "up":
      guard rest.isEmpty else { return .refuse(unsupportedOptions(verb)) }
      return requests([BrewMDMLocalHomebrewRequest(action: .update)])
    case "upgrade":
      return planUpgrade(flags: flags, operands: operands)
    case "install", "instal":
      return planInstall(flags: flags, operands: operands)
    case "uninstall", "uninstal", "remove", "rm":
      return planUninstall(verb: verb, flags: flags, operands: operands)
    default:
      if unavailableSubcommands.contains(verb) {
        return .refuse(managedPrefix + " \"brew \(verb)\" is not available here. BrewMDM runs brew update, upgrade, install and uninstall for you.\n")
      }
      return .refuse(usage)
    }
  }

  private static let caskFlags: Set<String> = ["--cask", "--casks"]
  private static let formulaFlags: Set<String> = ["--formula", "--formulae"]

  private static func planUpgrade(flags: [String], operands: [String]) -> BrewMDMLocalBrewPlan {
    if flags.contains(where: { caskFlags.contains($0) }) {
      return .refuse(managedPrefix + " Casks are upgraded by your administrator from the BrewMDM console.\n")
    }
    guard flags.allSatisfy({ formulaFlags.contains($0) }) else { return .refuse(unsupportedOptions("upgrade")) }
    guard !operands.isEmpty else {
      return requests([BrewMDMLocalHomebrewRequest(action: .upgradeAll)])
    }
    return requests(operands.map { BrewMDMLocalHomebrewRequest(action: .upgrade, operand: $0) })
  }

  private static func planInstall(flags: [String], operands: [String]) -> BrewMDMLocalBrewPlan {
    if flags.contains(where: { caskFlags.contains($0) }) {
      return .refuse(managedPrefix + " Apps (casks) cannot be installed from the command line on this Mac. Ask your administrator, or use the BrewMDM app's catalogue.\n")
    }
    guard flags.allSatisfy({ formulaFlags.contains($0) }) else { return .refuse(unsupportedOptions("install")) }
    guard !operands.isEmpty else { return .refuse(usage) }
    return requests(operands.map { BrewMDMLocalHomebrewRequest(action: .install, operand: $0) })
  }

  private static func planUninstall(verb: String, flags: [String], operands: [String]) -> BrewMDMLocalBrewPlan {
    let wantsCask = flags.contains(where: { caskFlags.contains($0) })
    let wantsFormula = flags.contains(where: { formulaFlags.contains($0) })
    guard !(wantsCask && wantsFormula),
      flags.allSatisfy({ caskFlags.contains($0) || formulaFlags.contains($0) })
    else { return .refuse(unsupportedOptions(verb)) }
    guard !operands.isEmpty else { return .refuse(usage) }
    return requests(operands.map {
      BrewMDMLocalHomebrewRequest(action: .uninstall, operand: $0, cask: wantsCask)
    })
  }

  static let usage = managedPrefix
    + " Use brew update, brew upgrade [formula ...], brew install <formula ...> or brew uninstall [--cask] <name ...>.\n"

  private static func unsupportedOptions(_ verb: String) -> String {
    managedPrefix + " Options are not available for \"brew \(verb)\" here; BrewMDM runs it with its managed settings.\n"
  }

  private static func requests(_ values: [BrewMDMLocalHomebrewRequest?]) -> BrewMDMLocalBrewPlan {
    guard !values.isEmpty else { return .refuse(usage) }
    var accepted: [BrewMDMLocalHomebrewRequest] = []
    for value in values {
      guard let value else {
        return .refuse(managedPrefix + " That is not a package name BrewMDM can manage.\n")
      }
      accepted.append(value)
    }
    return .forward(accepted)
  }

  /// One line per outcome. Success says what BrewMDM did; every other outcome
  /// is a refusal or failure that starts with `managedPrefix`.
  public static func message(
    for outcome: BrewMDMLocalHomebrewOutcome,
    request: BrewMDMLocalHomebrewRequest
  ) -> String {
    switch outcome {
    case .succeeded:
      switch request.action {
      case .update: return "BrewMDM updated Homebrew.\n"
      case .upgradeAll: return "BrewMDM upgraded the outdated formulae your policy allows.\n"
      case .upgrade: return "BrewMDM upgraded \(request.displayName).\n"
      case .install: return "BrewMDM installed \(request.displayName).\n"
      case .uninstall: return "BrewMDM uninstalled \(request.displayName).\n"
      }
    case .refusedByPolicy:
      return managedPrefix + " Your organisation's package policy does not allow this change. Contact your administrator.\n"
    case .refusedByFleetLocalWritesPolicy:
      return managedPrefix + " Your fleet's local Homebrew writes policy does not allow this change. Contact your administrator.\n"
    case .policyUnavailable:
      if request.action == .upgradeAll || request.action == .upgrade {
        return managedPrefix + " BrewMDM stopped because it could not verify the current package policy."
          + " Any completed upgrades remain in place. Try again later.\n"
      }
      return managedPrefix + " The device's package policy could not be verified, so nothing was changed. Try again later.\n"
    case .notPermitted:
      return managedPrefix + " This account cannot request managed Homebrew changes.\n"
    case .busy:
      return managedPrefix + " Another managed Homebrew change is running. Try again shortly.\n"
    case .recordingPending:
      return managedPrefix + " A managed change has not been recorded yet, so BrewMDM cannot confirm this one. Try again shortly.\n"
    case .failed:
      return managedPrefix + " The managed Homebrew change did not complete. Your administrator can see the result in the BrewMDM console.\n"
    case .unavailable:
      return managedPrefix + " The BrewMDM service is not available right now, so nothing was changed.\n"
    }
  }
}

/// Runs each forwarded request in order and stops at the first one that does
/// not succeed, as native Homebrew stops a multi-package command on error.
public struct BrewMDMLocalBrewCLI: Sendable {
  private let client: any BrewMDMDaemonLocalHomebrewRequesting

  public init(client: any BrewMDMDaemonLocalHomebrewRequesting) {
    self.client = client
  }

  public func run(arguments: [String]) async -> BrewMDMEnrollmentStatusCLIResult {
    let requests: [BrewMDMLocalHomebrewRequest]
    switch BrewMDMLocalBrewCommand.plan(arguments) {
    case .refuse(let message):
      return BrewMDMEnrollmentStatusCLIResult(standardOutput: message, exitStatus: EXIT_FAILURE)
    case .forward(let forwarded):
      requests = forwarded
    }
    var output = ""
    for request in requests {
      let outcome = (try? await client.localHomebrew(request)) ?? .unavailable
      output += BrewMDMLocalBrewCommand.message(for: outcome, request: request)
      guard outcome == .succeeded else {
        return BrewMDMEnrollmentStatusCLIResult(standardOutput: output, exitStatus: EXIT_FAILURE)
      }
    }
    return BrewMDMEnrollmentStatusCLIResult(standardOutput: output, exitStatus: EXIT_SUCCESS)
  }
}
