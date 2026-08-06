import BrewMDMXPC
import Testing

@testable import BrewMDMApp

@Suite("BrewMDM enrollment presentation")
struct BrewMDMEnrollmentPresentationTests {
    @Test("retains only the bounded locator presentation from the daemon status snapshot")
    func mapsAwaitingApproval() throws {
        let snapshot = try BrewMDMDaemonStatusSnapshot.awaitingApproval(
            verificationURI: "https://brewmdm.uk/activate-device?code=01HJKMNP",
            locatorCode: "01HJKMNP",
            expiresAt: 1_785_751_800,
            locatorRotated: true
        )

        #expect(BrewMDMAppStatus(snapshot: snapshot) == .awaitingApproval(
            BrewMDMEnrollmentPresentation(
                locatorCode: "01HJKMNP",
                verificationURI: "https://brewmdm.uk/activate-device?code=01HJKMNP",
                expiresAt: 1_785_751_800,
                locatorRotated: true
            )
        ))
    }
}
