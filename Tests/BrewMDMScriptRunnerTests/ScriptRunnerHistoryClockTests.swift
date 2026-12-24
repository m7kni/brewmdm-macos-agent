import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMScriptRunner

@Test("a withdrawn script last seen on a fast clock ages out after a full retention window")
func withdrawnScriptAfterClockCorrection() throws {
    let day: UInt64 = 86_400_000
    let now: UInt64 = 1_800_000_000_000
    let fast = now + 365 * day
    let instance = "10000000-0000-4000-8000-000000000001"
    let key = "request:20000000-0000-4000-8000-000000000002"
    var history = ScriptRunnerHistory(instanceId: instance, nowMilliseconds: now - 1)
    history.starts[key] = .init(startedAt: fast, seenAt: fast)
    func work(at time: UInt64) -> ScriptWorkPayloadV1 {
        ScriptWorkPayloadV1(
            instanceId: instance, signingKeyEpoch: 1,
            deviceKeySha256: String(repeating: "a", count: 64),
            issuedAt: time, expiresAt: time + ScriptWorkLimitsV1.lifetimeMilliseconds, entries: []
        )
    }

    history.note(nil, now: now)
    #expect(history.starts[key]?.seenAt == fast)
    history.note(work(at: now), now: now)
    let saved = try JSONEncoder().encode(history)
    var restored = try JSONDecoder().decode(ScriptRunnerHistory.self, from: saved)
    let boundary = now + 90 * day
    restored.note(work(at: boundary - 1), now: boundary - 1)
    #expect(restored.starts[key] != nil)
    restored.note(work(at: boundary), now: boundary)
    #expect(restored.starts[key] == nil)
}
