import BrewMDMBuild
import Foundation
import Synchronization
import Testing

@testable import BrewMDMXPC

@Suite("daemon status XPC policy state")
struct DaemonPolicyStateXPCTests {
    @Test("the policy state is read only when asked for and survives the archive", arguments: [
        BrewMDMDaemonPolicyState.active, .notAssigned, .unverified,
    ])
    func policyStateIsOptIn(state: BrewMDMDaemonPolicyState) async throws {
        let reads = ReadCounter()
        let service = BrewMDMDaemonStatusService(
            provider: EnrolledStatusProvider(),
            readPolicyState: {
                reads.increment()
                return state
            }
        )

        #expect(try await replyState(service, .init(requestIdentifier: UUID())) == nil)
        #expect(reads.count == 0)

        let request = try archived(
            BrewMDMDaemonStatusXPCRequest(requestIdentifier: UUID(), includePolicyState: true)
        )
        #expect(request.includePolicyState)
        #expect(try await replyState(service, request) == state)
        #expect(reads.count == 1)
    }

    @Test("a daemon without a policy state reader still answers")
    func missingReaderOmitsState() async throws {
        let service = BrewMDMDaemonStatusService(provider: EnrolledStatusProvider())
        let request = BrewMDMDaemonStatusXPCRequest(requestIdentifier: UUID(), includePolicyState: true)
        #expect(try await replyState(service, request) == nil)
    }
}

private func archived<T: NSObject & NSSecureCoding>(_ value: T) throws -> T {
    let data = try NSKeyedArchiver.archivedData(withRootObject: value, requiringSecureCoding: true)
    return try #require(try NSKeyedUnarchiver.unarchivedObject(ofClass: T.self, from: data))
}

/// The state a client decodes from the archived reply.
private func replyState(
    _ service: BrewMDMDaemonStatusService,
    _ request: BrewMDMDaemonStatusXPCRequest
) async throws -> BrewMDMDaemonPolicyState? {
    let data: Data? = await withCheckedContinuation { continuation in
        service.status(request) { reply in
            continuation.resume(returning: try? NSKeyedArchiver.archivedData(
                withRootObject: reply, requiringSecureCoding: true
            ))
        }
    }
    let decoded = try NSKeyedUnarchiver.unarchivedObject(
        ofClass: BrewMDMDaemonStatusXPCReply.self, from: try #require(data)
    )
    return try #require(decoded).reply.policyState
}

private struct EnrolledStatusProvider: BrewMDMDaemonStatusProviding {
    func daemonStatus() -> BrewMDMDaemonStatusSnapshot { .init(state: .enrolled) }
}

private final class ReadCounter: Sendable {
    private let value = Mutex(0)
    var count: Int { value.withLock { $0 } }
    func increment() { value.withLock { $0 += 1 } }
}
