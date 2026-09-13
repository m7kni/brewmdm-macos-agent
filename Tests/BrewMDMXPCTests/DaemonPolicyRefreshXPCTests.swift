import Foundation
import Testing

@testable import BrewMDMXPC

@Suite("daemon policy refresh XPC")
struct DaemonPolicyRefreshXPCTests {
    @Test("the request and reply carry only the correlation UUID and closed outcome")
    func closedWireContract() throws {
        let identifier = UUID()
        let request = BrewMDMDaemonPolicyRefreshXPCRequest(requestIdentifier: identifier)
        let reply = BrewMDMDaemonPolicyRefreshXPCReply(
            requestIdentifier: identifier,
            outcome: .refreshed
        )

        #expect(request.requestIdentifier == identifier)
        #expect(try BrewMDMDaemonPolicyRefreshReplyValidator.validate(reply, for: identifier) == .refreshed)
    }

    @Test("the fixed signing requirement admits containment and rejects another executable identity")
    func containmentSigningRequirementIsClosed() throws {
        let configuration = try BrewMDMDaemonPolicyRefreshLaunchConfiguration.make(
            signingInfo: SigningInfoFixture(.init(
                teamIdentifier: "ABCDE12345",
                bundleIdentifier: BrewMDMExecutableContract.daemonBundleIdentifier
            ))
        )

        #expect(configuration.clientIdentity.bundleIdentifier == String(
            BrewMDMExecutableContract.daemonBundleIdentifier.dropLast(".daemon".count)
        ) + ".containment")
        #expect(!configuration.clientIdentity.designatedRequirement.contains(BrewMDMExecutableContract.cliBundleIdentifier))

        let containmentConfiguration = try BrewMDMContainmentPolicyRefreshLaunchConfiguration.make(
            signingInfo: SigningInfoFixture(.init(
                teamIdentifier: "ABCDE12345",
                bundleIdentifier: configuration.clientIdentity.bundleIdentifier
            ))
        )
        #expect(containmentConfiguration.daemonIdentity == configuration.daemonIdentity)
    }

    @Test("the shared refresh admits eight waiters, survives caller cancellation, and resets")
    func sharedRefreshIsBoundedCancellationSafeAndResets() async throws {
        let performer = BlockingRefreshPerformer()
        let coalescer = BrewMDMDaemonPolicyRefreshCoalescer(performer: performer)
        let replies = RefreshReplyLedger()
        let cancellationCount = 4

        let leader = Task { await coalescer.refreshPolicy() }
        await performer.waitUntilStarted(count: 1)
        let callers = (0...BrewMDMDaemonPolicyRefreshCoalescer.maximumWaiters).map { index in
            Task {
                let outcome = await coalescer.refreshPolicy()
                await replies.record(outcome, for: index)
                return outcome
            }
        }
        // Receiving refusal is the barrier: it can occur only after the actor
        // has admitted all eight waiters to the existing in-flight task.
        let refusedIndex = await replies.waitForRefusal()

        #expect(await performer.networkRefreshes == 1)
        #expect(await performer.policyAcknowledgementJournalFlushes == 1)
        #expect(await performer.versionLockReceiptJournalFlushes == 1)
        #expect(await replies.count == 1)

        leader.cancel()
        #expect(leader.isCancelled)
        var activeCallers = callers.enumerated().filter { $0.offset != refusedIndex }.map(\.element)
        var replacements: [Task<BrewMDMDaemonPolicyRefreshOutcome, Never>] = []
        for _ in 0..<cancellationCount {
            let cancelled = activeCallers.removeFirst()
            cancelled.cancel()
            #expect(cancelled.isCancelled)
            #expect(await cancelled.value == .refused)

            let replacement = Task { await coalescer.refreshPolicy() }
            replacements.append(replacement)
            await coalescer.waitUntilActiveWaiterCount(
                BrewMDMDaemonPolicyRefreshCoalescer.maximumWaiters
            )
            activeCallers.append(replacement)
            #expect(await performer.networkRefreshes == 1)
        }

        await performer.complete()
        #expect(await leader.value == .refreshed)
        var outcomes: [BrewMDMDaemonPolicyRefreshOutcome] = []
        for caller in callers { outcomes.append(await caller.value) }
        for replacement in replacements { outcomes.append(await replacement.value) }
        #expect(outcomes.filter { $0 == .refreshed }.count
            == BrewMDMDaemonPolicyRefreshCoalescer.maximumWaiters)
        #expect(outcomes.filter { $0 == .refused }.count == cancellationCount + 1)

        let fresh = Task { await coalescer.refreshPolicy() }
        await performer.waitUntilStarted(count: 2)
        #expect(await performer.networkRefreshes == 2)
        await performer.complete()
        #expect(await fresh.value == .refreshed)
    }
}

private struct SigningInfoFixture: BrewMDMSelfSigningInfoProviding {
    let value: BrewMDMSelfSigningInfo
    init(_ value: BrewMDMSelfSigningInfo) { self.value = value }
    func selfSigningInfo() throws -> BrewMDMSelfSigningInfo { value }
}

private actor BlockingRefreshPerformer: BrewMDMDaemonPolicyRefreshPerforming {
    private var completions: [CheckedContinuation<Void, Never>] = []
    private var startWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private(set) var networkRefreshes = 0
    private(set) var policyAcknowledgementJournalFlushes = 0
    private(set) var versionLockReceiptJournalFlushes = 0

    func refreshPolicy() async -> BrewMDMDaemonPolicyRefreshOutcome {
        networkRefreshes += 1
        policyAcknowledgementJournalFlushes += 1
        versionLockReceiptJournalFlushes += 1
        let startCount = networkRefreshes
        startWaiters.removeValue(forKey: startCount)?.resume()
        await withCheckedContinuation { completions.append($0) }
        return .refreshed
    }

    func waitUntilStarted(count: Int) async {
        if networkRefreshes >= count { return }
        await withCheckedContinuation { startWaiters[count] = $0 }
    }

    func complete() {
        let pending = completions
        completions = []
        for completion in pending { completion.resume() }
    }
}

private actor RefreshReplyLedger {
    private var outcomes: [Int: BrewMDMDaemonPolicyRefreshOutcome] = [:]
    private var refusalWaiter: CheckedContinuation<Int, Never>?

    var count: Int { outcomes.count }

    func record(_ outcome: BrewMDMDaemonPolicyRefreshOutcome, for index: Int) {
        outcomes[index] = outcome
        if outcome == .refused {
            refusalWaiter?.resume(returning: index)
            refusalWaiter = nil
        }
    }

    func waitForRefusal() async -> Int {
        if let refusal = outcomes.first(where: { $0.value == .refused }) { return refusal.key }
        return await withCheckedContinuation { refusalWaiter = $0 }
    }
}
