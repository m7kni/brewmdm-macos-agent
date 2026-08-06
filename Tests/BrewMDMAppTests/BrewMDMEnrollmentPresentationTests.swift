import BrewMDMXPC
import Foundation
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

    @Test("rejects an awaiting-approval reply with missing presentation fields")
    func rejectsMissingAwaitingApprovalPresentation() throws {
        let data = try encodedAwaitingApprovalReply(
            verificationURI: nil,
            locatorCode: "01HJKMNP",
            expiresAt: 1_785_751_800
        )

        let decoder = try NSKeyedUnarchiver(forReadingFrom: data)
        defer { decoder.finishDecoding() }
        #expect(BrewMDMDaemonStatusXPCReply(coder: decoder) == nil)
    }

    @Test("rejects an awaiting-approval reply with an invalid verification presentation")
    func rejectsInvalidAwaitingApprovalPresentation() throws {
        let data = try encodedAwaitingApprovalReply(
            verificationURI: "http://brewmdm.uk/activate-device?code=01HJKMNP",
            locatorCode: "01HJKMNP",
            expiresAt: 1_785_751_800
        )

        let decoder = try NSKeyedUnarchiver(forReadingFrom: data)
        defer { decoder.finishDecoding() }
        #expect(BrewMDMDaemonStatusXPCReply(coder: decoder) == nil)
    }
}

private func encodedAwaitingApprovalReply(
    verificationURI: String?,
    locatorCode: String?,
    expiresAt: UInt64?
) throws -> Data {
    let encoder = NSKeyedArchiver(requiringSecureCoding: true)
    encoder.encode(UUID() as NSUUID, forKey: "requestIdentifier")
    encoder.encode(BrewMDMDaemonStatusState.awaitingApproval.rawValue as NSString, forKey: "state")
    encoder.encode(verificationURI as NSString?, forKey: "verificationURI")
    encoder.encode(locatorCode as NSString?, forKey: "locatorCode")
    encoder.encode(expiresAt.map(NSNumber.init(value:)), forKey: "expiresAt")
    encoder.encode(false, forKey: "locatorRotated")
    encoder.finishEncoding()
    return encoder.encodedData
}
