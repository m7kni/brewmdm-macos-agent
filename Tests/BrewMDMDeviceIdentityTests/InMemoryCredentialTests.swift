import Foundation
import Testing
@testable import BrewMDMDeviceIdentity

@Test("claim and session credentials expose only explicit borrowed bytes")
func credentialsExposeOnlyExplicitBorrowedBytes() throws {
    let claimBytes = Data(0..<32)
    let sessionBytes = Data((0..<32).reversed())
    let claim = try DeviceClaimSecret(bytes: claimBytes)
    let session = try DeviceSessionCredential(bytes: sessionBytes)

    let borrowedClaim = claim.withUnsafeBytes { Data($0) }
    let borrowedSession = session.withUnsafeBytes { Data($0) }

    #expect(borrowedClaim == claimBytes)
    #expect(borrowedSession == sessionBytes)
    let claimType: Any.Type = DeviceClaimSecret.self
    let sessionType: Any.Type = DeviceSessionCredential.self
    #expect(!(claimType is any Encodable.Type))
    #expect(!(claimType is any Decodable.Type))
    #expect(!(claimType is any RawRepresentable.Type))
    #expect(!(claimType is any LosslessStringConvertible.Type))
    #expect(!(sessionType is any Encodable.Type))
    #expect(!(sessionType is any Decodable.Type))
    #expect(!(sessionType is any RawRepresentable.Type))
    #expect(!(sessionType is any LosslessStringConvertible.Type))
}

@Test("credential descriptions reflection and dumps are redacted")
func credentialDescriptionsReflectionAndDumpsAreRedacted() throws {
    let secretText = "claim-or-session-material-must-never-appear"
    let bytes = Data(secretText.utf8.prefix(32))
    let claim = try DeviceClaimSecret(bytes: bytes)
    let session = try DeviceSessionCredential(bytes: bytes)

    for value in [claim as Any, session as Any] {
        var dumped = ""
        dump(value, to: &dumped)
        let rendered = [
            String(describing: value),
            String(reflecting: value),
            dumped,
            Mirror(reflecting: value).children.map { String(describing: $0.value) }.joined(),
        ].joined(separator: "\n")

        #expect(!rendered.contains(secretText.prefix(32)))
        #expect(rendered.lowercased().contains("redacted"))
    }
}

@Test("credentials reject every non-protocol byte length with a fixed error")
func credentialsRejectInvalidLengths() {
    for byteCount in [0, 31, 33, 1_024] {
        #expect(throws: DeviceIdentityError.invalidCredential) {
            _ = try DeviceClaimSecret(bytes: Data(repeating: 0x41, count: byteCount))
        }
        #expect(throws: DeviceIdentityError.invalidCredential) {
            _ = try DeviceSessionCredential(bytes: Data(repeating: 0x42, count: byteCount))
        }
    }
}

@Test("mutable credential storage is zeroized before deallocation")
func mutableCredentialStorageIsZeroizedBeforeDeallocation() throws {
    var observedBytes: [UInt8]?
    do {
        _ = SecretBytes(
            bytes: Data(repeating: 0xA5, count: 32),
            deallocationObserver: { observedBytes = Array($0) }
        )
    }

    #expect(observedBytes == Array(repeating: 0, count: 32))
}
