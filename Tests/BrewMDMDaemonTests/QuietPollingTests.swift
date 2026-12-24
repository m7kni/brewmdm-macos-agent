import BrewMDMReportingTransport
import BrewMDMXPC
import Foundation
import Synchronization
import Testing

@testable import BrewMDMDaemonExecutable

@Suite("Idle polling")
struct QuietPollingTests {
  @Test("an unavailable setup read pauses repeated requests, observes Retry-After and resets on success")
  func unavailableSetup() async throws {
    let clock = Mutex(SuspendingClock.now)
    let attempts = Mutex(0)
    let reader = BrewMDMDaemonSetupProgressReader(
      now: { clock.withLock { $0 } }, random: { 1 },
      fetch: {
        let index = attempts.withLock { count in
          count += 1
          return count }
        if index == 3 {
          let rows = ["enrolment", "agent", "policy", "software"].map {
            ["task": $0, "state": "done", "nextStep": "none"]
          }
          let body = try JSONSerialization.data(withJSONObject: ["readAt": "2025-01-01T00:00:00Z", "tasks": rows])
          return AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: body)
        }
        return AgentHTTPResponse(statusCode: 503, retryAfter: index == 2 ? "420" : nil, body: Data())
      })
    for _ in 0..<2 {
      #expect(await reader.read() == nil)
      clock.withLock { $0 += .seconds(60) }
    }
    #expect(attempts.withLock { $0 } == 1)
    #expect(await reader.read() == nil)
    clock.withLock { $0 += .seconds(419) }
    #expect(await reader.read() == nil)
    #expect(attempts.withLock { $0 } == 2)
    clock.withLock { $0 += .seconds(1) }
    #expect(await reader.read()?.tasks.count == 4)
    #expect(await reader.read() == nil)
    clock.withLock { $0 += .seconds(120) }
    #expect(await reader.read() == nil)
    #expect(attempts.withLock { $0 } == 5)
  }

  @Test("repeated outages spread the next background request and cap its delay")
  func backgroundDelay() {
    var slow = BackgroundPollBackoff(floor: 300, random: { 1 })
    var fast = BackgroundPollBackoff(floor: 300, random: { 0 })
    #expect(slow.failure() == .seconds(600))
    #expect(fast.failure() == .seconds(300))
    for _ in 0..<500 {
      #expect(slow.failure() == .seconds(900))
      #expect(fast.failure() == .seconds(450))
    }
    slow.reset()
    #expect(slow.failure() == .seconds(600))
  }
}

@Test("facts retry with jitter and resume the six hour interval on success")
func factsRecovery() async {
  let delays = Mutex<[Duration]>([])
  let counter = Mutex(0)
  await publishDeviceFacts(
    report: {
      let index = counter.withLock { count in
        count += 1
        return count
      }
      if index != 3 { throw DeviceFactsReportError.unavailable }
    },
    random: { 1 },
    sleep: { delay in
      let count = delays.withLock { values in
        values.append(delay)
        return values.count
      }
      if count == 4 { throw CancellationError() }
    })
  #expect(delays.withLock { $0 } == [.seconds(600), .seconds(900), .seconds(21600), .seconds(600)])
}
