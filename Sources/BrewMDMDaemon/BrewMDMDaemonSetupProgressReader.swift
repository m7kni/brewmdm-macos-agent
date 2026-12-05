import BrewMDMReportingTransport
import BrewMDMXPC

/// Reads from the daemon's authenticated reporting origin. There is no local
/// setup state, and no peer-provided selector or credential. A busy read is not
/// queued (for example, if a window is closed and reopened during a network wait).
actor BrewMDMDaemonSetupProgressReader {
  private let custodian: BrewMDMEnrollmentCustodian
  private var reading = false

  init(custodian: BrewMDMEnrollmentCustodian) {
    self.custodian = custodian
  }

  func read() async -> BrewMDMSetupProgress? {
    guard !reading else { return nil }
    reading = true
    defer { reading = false }

    do {
      let origin = try await custodian.reportingOrigin()
      let transport = try URLSessionAgentHTTPTransport(baseOrigin: origin)
      let credential = try await custodian.acquireSession()
      let result = try await transport.setupProgress(credential: credential)
      guard result.statusCode == 200 else { return nil }
      return try BrewMDMSetupProgress.decodeServerResponse(result.body)
    } catch {
      return nil
    }
  }
}
