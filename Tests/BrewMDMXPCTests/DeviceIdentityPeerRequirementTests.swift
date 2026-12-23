import Foundation
import Testing
@testable import BrewMDMXPC

@Suite("device identity peer requirement")
struct DeviceIdentityPeerRequirementTests {
    private func requirement(user: uid_t, group: gid_t) -> String? {
        BrewMDMRootHelperListener.deviceIdentityRequirement(
            for: BrewMDMTrustedPeerIdentity(
                effectiveUserIdentifier: user,
                effectiveGroupIdentifier: group,
                processIdentifier: 42,
                auditSessionIdentifier: 7
            ),
            serviceAccount: (311, 312),
            serviceAccountRequirement: "the service account's programs",
            rootRequirement: "the script runner"
        )
    }

    @Test("root connects only as the script runner, and the service account never does")
    func eachAccountHasItsOwnPrograms() {
        #expect(requirement(user: 0, group: 0) == "the script runner")
        #expect(requirement(user: 311, group: 312) == "the service account's programs")
    }

    @Test("every other peer is refused", arguments: [(501, 20), (0, 20), (311, 20), (0, 312), (501, 0)] as [(uid_t, gid_t)])
    func othersAreRefused(user: uid_t, group: gid_t) {
        #expect(requirement(user: user, group: group) == nil)
    }
}
