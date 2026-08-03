import Foundation
import Testing
@testable import BrewMDMReportingTransport

@Suite("reporting retry policy")
struct ReportingRetryPolicyTests {
    @Test("uses full jitter from a five second exponential base and fifteen minute cap")
    func fullJitterAndCap() {
        let policy = ReportingRetryPolicy(
            now: { Date(timeIntervalSince1970: 1_785_744_000) },
            random: { 0.5 }
        )

        #expect(policy.delay(forRetryOrdinal: 1, retryAfter: nil) == 2.5)
        #expect(policy.delay(forRetryOrdinal: 9, retryAfter: nil) == 450)
    }

    @Test("honours only canonical bounded Retry-After values")
    func retryAfterValidation() {
        let policy = ReportingRetryPolicy(
            now: { Date(timeIntervalSince1970: 1_785_744_000) },
            random: { 0.5 }
        )

        #expect(policy.delay(forRetryOrdinal: 1, retryAfter: "600") == 600)
        #expect(
            policy.delay(
                forRetryOrdinal: 1,
                retryAfter: "Mon, 03 Aug 2026 08:10:00 GMT"
            ) == 600
        )
        for invalid in ["060", "+1", "901", "0, 1", " 1", "invalid"] {
            #expect(policy.delay(forRetryOrdinal: 1, retryAfter: invalid) == 2.5)
        }
    }
}
