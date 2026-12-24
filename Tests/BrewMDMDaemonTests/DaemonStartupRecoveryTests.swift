import BrewMDMDaemon
import Foundation
import Synchronization
import Testing

@testable import BrewMDMDaemonExecutable

@Suite("Daemon startup recovery", .serialized)
struct DaemonStartupRecoveryTests {
  @Test("Retry draws respect protocol ceilings and server floors at both ends of the window")
  func retryWindows() {
    #expect(DaemonRetryDelay.seconds(5, maximum: 10, draw: { $0 }) == 6)
    #expect(DaemonRetryDelay.seconds(10, maximum: 10, draw: { $0 }) == 8)
    #expect(DaemonRetryDelay.seconds(300, maximum: 300, draw: { $0 }) == 240)
    #expect(DaemonRetryDelay.seconds(300, maximum: 300, minimum: 290, draw: { $0 }) == 290)
    #expect(DaemonRetryDelay.seconds(300, maximum: 300, minimum: 600, draw: { $0 }) == 600)
    #expect(DaemonRetryDelay.seconds(300, draw: { $0 }) == 375)
    #expect(DaemonRetryDelay.seconds(600, maximum: 600, draw: { _ in 0 }) == 600)
    #expect(DaemonRetryDelay.seconds(600, maximum: 600, draw: { $0 }) == 480)
  }

  @Test("Each startup failure draws a fresh delay, including preserved health failures")
  func spreadsStartupFailures() async {
    let probe = StartupRecoveryProbe(outcomes: [.failure, .preservedFailure, .success])
    let draws = Mutex([0.0, 1.0])
    let recovery = DaemonStartupRecovery(
      random: { draws.withLock { $0.removeFirst() } },
      sleep: { duration in await probe.recordSleep(duration) })
    let started: Bool? = await recovery.acquire(attempt: { try await probe.attempt() }, updateHealth: { _ in })
    #expect(started == true)
    #expect(await probe.sleeps() == [.seconds(30), .milliseconds(37500)])
  }

  @Test("An offline first start still acquires the runtime when the network returns a week later")
  func offlineFirstStart() async {
    let elapsed = Mutex(Duration.zero)
    let week = Duration.seconds(7 * 24 * 3600)
    let recovery = DaemonStartupRecovery(sleep: { delay in
      try elapsed.withLock { time in
        guard delay > .zero, time < week else { throw CancellationError() }
        time += delay
      }
    })
    let probe = StartupRecoveryProbe(outcomes: [])
    let started: Bool? = await recovery.acquire(
      attempt: {
        guard elapsed.withLock({ $0 >= week }) else { throw URLError(.notConnectedToInternet) }
        return true
      },
      updateHealth: { health in await probe.recordHealth(health) }
    )
    #expect(started == true)
    let states = await probe.healthStates()
    #expect(states.first == .runtimeNotStarted)
    #expect(states.last == .runtimeStarted)
    #expect(states.dropLast().allSatisfy { $0 == .runtimeNotStarted })
  }

  @Test("a failed startup retries once the dependency becomes available")
  func retriesAfterDependencyRecovery() async {
    let probe = StartupRecoveryProbe(outcomes: [.failure, .success])
    let recovery = DaemonStartupRecovery(
      retryDelay: .seconds(30),
      random: { 0 },
      sleep: { duration in await probe.recordSleep(duration) }
    )

    let started: Bool? = await recovery.acquire(
      attempt: { try await probe.attempt() },
      beforeRetry: { await probe.recordRetry() },
      updateHealth: { health in await probe.recordHealth(health) }
    )

    #expect(started == true)
    #expect(await probe.attemptCount() == 2)
    #expect(await probe.sleeps() == [.seconds(30)])
    #expect(await probe.retryCount() == 1)
    #expect(await probe.healthStates() == [.runtimeNotStarted, .runtimeStarted])
  }

  @Test("a cancelled retry does not make another startup attempt")
  func cancellationStopsRetrySchedule() async {
    let probe = StartupRecoveryProbe(outcomes: [.failure])
    let recovery = DaemonStartupRecovery(
      retryDelay: .seconds(30),
      random: { 0 },
      sleep: { duration in
        await probe.recordSleep(duration)
        throw CancellationError()
      }
    )

    let started: Bool? = await recovery.acquire(
      attempt: { try await probe.attempt() },
      beforeRetry: { await probe.recordRetry() },
      updateHealth: { health in await probe.recordHealth(health) }
    )

    #expect(started == nil)
    #expect(await probe.attemptCount() == 1)
    #expect(await probe.sleeps() == [.seconds(30)])
    #expect(await probe.retryCount() == 1)
    #expect(await probe.healthStates() == [.runtimeNotStarted])
  }

  @Test("runtime-not-started health uses the failed-closed endpoint state")
  func healthStatesAreUnambiguous() {
    #expect(RuntimeStartupHealth.runtimeNotStarted.snapshot.state == .failedClosed)
    #expect(RuntimeStartupHealth.runtimeStarted.snapshot.state == .enrolled)
  }

  @Test("a deliberate command-observation decline names its fixed handoff remedy")
  func commandObservationRuntimeDeclineIsActionable() {
    #expect(
      CommandObservationRuntimeStartup.declineMessage(for: .shimInvalid)
        == "event=command-observation-runtime-declined status=shim-invalid remedy=repair-command-observation-handoff"
    )
  }

  @Test("an empty desired state reaches daemon runtime startup")
  func emptyDesiredStateReachesRuntimeStartup() {
    #expect(
      DaemonRuntimeSurfaceStartup(.converged(policyAssigned: false)) == .start(policyAssigned: false)
    )
  }

  @Test("a policy refresh that fails does not hold back the daemon runtime")
  func policyFaultReachesRuntimeStartup() {
    #expect(DaemonRuntimeSurfaceStartup(.notConverging) == .startAwaitingPolicy)
    #expect(DaemonRuntimeSurfaceStartup(.cancelled) == .retry)
  }

  @Test("policy-gated work waits for an answered refresh and then runs once")
  func gatedWorkWaitsForPolicy() async {
    let probe = StartupRecoveryProbe(outcomes: [.preservedFailure, .preservedFailure, .success])
    await DaemonPolicyGatedWork(recovery: DaemonStartupRecovery(
      random: { 0 },
      sleep: { duration in await probe.recordSleep(duration) }
    )).run(
      awaitingPolicy: true,
      refresh: { _ = try await probe.attempt() },
      beforeRetry: { await probe.recordRetry() },
      work: { await probe.recordWork() }
    )

    #expect(await probe.attemptCount() == 3)
    #expect(await probe.sleeps() == [.seconds(30), .seconds(30)])
    #expect(await probe.retryCount() == 2)
    #expect(await probe.attemptsBeforeWork() == [3])
  }

  @Test("policy-gated work never runs when the daemon stops during the wait")
  func gatedWorkStaysClosedWhenStopped() async {
    let probe = StartupRecoveryProbe(outcomes: [.preservedFailure])
    await DaemonPolicyGatedWork(recovery: DaemonStartupRecovery(
      random: { 0 },
      sleep: { _ in throw CancellationError() }
    )).run(
      awaitingPolicy: true,
      refresh: { _ = try await probe.attempt() },
      work: { await probe.recordWork() }
    )

    #expect(await probe.attemptCount() == 1)
    #expect(await probe.attemptsBeforeWork().isEmpty)
  }

  @Test("policy-gated work starts at once when startup had an answer")
  func gatedWorkStartsWithAnswer() async {
    let probe = StartupRecoveryProbe(outcomes: [])
    await DaemonPolicyGatedWork(recovery: DaemonStartupRecovery()).run(
      awaitingPolicy: false,
      refresh: { _ = try await probe.attempt() },
      work: { await probe.recordWork() }
    )

    #expect(await probe.attemptsBeforeWork() == [0])
  }

  @Test("a Mac waiting for its configuration keeps its status and reads again every 30 seconds")
  func waitsForConfigurationWithoutFailingClosed() async {
    let probe = StartupRecoveryProbe(outcomes: [.notConfigured, .notConfigured, .success])
    let recovery = DaemonStartupRecovery(
      random: { 0 },
      sleep: { duration in await probe.recordSleep(duration) }
    )

    let started: Bool? = await recovery.acquire(
      attempt: { try await probe.attempt() },
      beforeRetry: { await probe.recordRetry() },
      updateHealth: { health in await probe.recordHealth(health) }
    )

    #expect(started == true)
    #expect(await probe.attemptCount() == 3)
    #expect(await probe.sleeps() == [.seconds(30), .seconds(30)])
    #expect(await probe.healthStates() == [.runtimeStarted])
  }

  @Test("a terminal policy status survives until the next retry")
  func preservesSpecificTerminalStatus() async {
    let probe = StartupRecoveryProbe(outcomes: [.preservedFailure])
    let recovery = DaemonStartupRecovery(
      retryDelay: .seconds(30),
      random: { 0 },
      sleep: { duration in
        await probe.recordSleep(duration)
        throw CancellationError()
      }
    )

    let started: Bool? = await recovery.acquire(
      attempt: { try await probe.attempt() },
      beforeRetry: { await probe.recordRetry() },
      updateHealth: { health in await probe.recordHealth(health) }
    )

    #expect(started == nil)
    #expect(await probe.retryCount() == 1)
    #expect(await probe.healthStates().isEmpty)
  }
}

private actor StartupRecoveryProbe {
  enum Outcome: Sendable { case failure, preservedFailure, notConfigured, success }

  private var outcomes: [Outcome]
  private var recordedSleeps: [Duration] = []
  private var recordedHealth: [RuntimeStartupHealth] = []
  private var attempts = 0
  private var retries = 0
  private var workStarts: [Int] = []

  init(outcomes: [Outcome]) {
    self.outcomes = outcomes
  }

  func attempt() throws -> Bool {
    attempts += 1
    switch outcomes.removeFirst() {
    case .failure: throw StartupRecoveryError.unavailable
    case .preservedFailure: throw StartupRecoveryPreservedError.policyNotConverging
    case .notConfigured: throw BrewMDMEnrollmentNotConfigured()
    case .success: return true
    }
  }

  func recordSleep(_ duration: Duration) {
    recordedSleeps.append(duration)
  }

  func recordHealth(_ health: RuntimeStartupHealth) {
    recordedHealth.append(health)
  }

  func recordRetry() { retries += 1 }
  func recordWork() { workStarts.append(attempts) }
  func attemptsBeforeWork() -> [Int] { workStarts }

  func attemptCount() -> Int { attempts }
  func sleeps() -> [Duration] { recordedSleeps }
  func healthStates() -> [RuntimeStartupHealth] { recordedHealth }
  func retryCount() -> Int { retries }
}

private enum StartupRecoveryError: Error { case unavailable }
private enum StartupRecoveryPreservedError: RuntimeStartupHealthPreservingError {
  case policyNotConverging
}
