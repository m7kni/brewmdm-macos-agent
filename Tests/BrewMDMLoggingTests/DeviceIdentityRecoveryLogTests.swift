import Testing
@testable import BrewMDMLogging

@Suite("device identity recovery logging")
struct DeviceIdentityRecoveryLogTests {
    @Test("ACL-refusal recovery has a closed info-level shape")
    func aclRefusalRecoveryShape() {
        let record = BrewMDMEndpointLogRecord(
            component: .rootHelper,
            event: .deviceIdentityKeyRecovered,
            cause: .deviceIdentityACLRefused
        )
        #expect(record.level == .info)
        #expect(record.message == "event=device-identity-key-recovered cause=device-identity-acl-refused")
    }
}
