import AppKit
import BrewMDMXPC
import Darwin
import OSLog
import Security

@MainActor
struct BrewMDMAppRelaunch {
  let bundleURL: URL
  let identity: BrewMDMCodeSigningIdentity
  let policy: BrewMDMAppRelaunchPolicy

  private let logger = Logger(subsystem: BrewMDMExecutableContract.appBundleIdentifier, category: "relaunch")

  func run(status: BrewMDMStatusViewModel) async {
    guard geteuid() != 0 else { return }
    logger.notice("Companion started, version \(policy.runningVersion, privacy: .public)")
    guard policy.canMonitor else { return }
    while !Task.isCancelled {
      let idle = isIdle(status: status)
      var replacementVersion: String?
      // A draft can block the handoff and still show a verified update is ready.
      if let version = installedVersion(),
        policy.shouldRelaunch(
          installedVersion: version, isRunning: !Task.isCancelled, isIdle: idle || status.hasUnsavedText,
          isTrusted: validatesReplacement(version: version)
        )
      {
        replacementVersion = version
      }
      status.setReplacementReady(replacementVersion != nil)
      if idle, let version = replacementVersion, let replacement = await openReplacement(version: version)
      {
        // Launch Services can suspend while a user opens a dialog or starts a request.
        // Keep the old process alive until that work has finished.
        while !Task.isCancelled, !replacement.isTerminated, !isIdle(status: status) {
          do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
        if !Task.isCancelled, !replacement.isTerminated {
          logger.notice("Companion handing off to version \(version, privacy: .public)")
          NSApp.terminate(nil)
          return
        }
      }
      do { try await Task.sleep(for: .seconds(10)) } catch { return }
    }
  }

  private func isIdle(status: BrewMDMStatusViewModel) -> Bool {
    !status.hasUserWorkInFlight && NSApp.modalWindow == nil && !NSApp.windows.contains {
      $0.attachedSheet != nil || ($0 is NSSavePanel && $0.isVisible)
    }
  }

  private func installedVersion() -> String? {
    // Bundle.main retains the running bundle's data. Read the replacement directly.
    let plistURL = bundleURL.appending(path: "Contents/Info.plist")
    guard let bytes = try? Data(contentsOf: plistURL),
      let plist = try? PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any]
    else { return nil }
    return plist[BrewMDMAppRelaunchPolicy.bundleVersionKey] as? String
  }

  private func validatesReplacement(version: String) -> Bool {
    var code: SecStaticCode?
    var requirement: SecRequirement?
    var signingInfo: CFDictionary?
    let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
    guard SecStaticCodeCreateWithPath(bundleURL as CFURL, SecCSFlags(), &code) == errSecSuccess,
      let code,
      SecRequirementCreateWithString(identity.designatedRequirement as CFString, SecCSFlags(), &requirement) == errSecSuccess,
      let requirement,
      SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess,
      SecCodeCopySigningInformation(code, SecCSFlags(), &signingInfo) == errSecSuccess,
      let info = signingInfo as? [CFString: Any],
      let plist = info[kSecCodeInfoPList] as? [String: Any],
      plist["CFBundleIdentifier"] as? String == identity.bundleIdentifier
    else { return false }
    return plist[BrewMDMAppRelaunchPolicy.bundleVersionKey] as? String == version
  }

  private func openReplacement(version: String) async -> NSRunningApplication? {
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = false
    configuration.addsToRecentItems = false
    configuration.promptsUserIfNeeded = false
    configuration.allowsRunningApplicationSubstitution = false
    configuration.createsNewApplicationInstance = true
    configuration.arguments = ["-\(BrewMDMAppRelaunchPolicy.expectedVersionKey)", version]

    guard !Task.isCancelled,
      let replacement = try? await NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration),
      replacement.processIdentifier != NSRunningApplication.current.processIdentifier
    else { return nil }
    return replacement
  }
}
