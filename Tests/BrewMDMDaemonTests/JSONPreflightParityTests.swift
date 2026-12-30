@testable import BrewMDMEnrollmentTransport
import BrewMDMMacOSProcess
@testable import BrewMDMReportingTransport
import Foundation
import Testing

struct JSONPreflightParityTests {
    @Test func callerVerdicts() throws {
        let identifier = "123e4567-e89b-42d3-a456-426614174000"
        let accepted = "2026-08-03T10:00:00Z"
        let containment = """
        {"status":"committed","receipt":{"executionId":"\(identifier)",\
        "acceptedAt":"\(accepted)","complianceStatus":"compliant"}}
        """
        let inventory = """
        {"status":"committed","receipt":{"id":"\(identifier)","collectedAt":"\(accepted)",\
        "acceptedAt":"\(accepted)","becameCurrent":true}}
        """
        let page = #"{"protocolVersion":1,"scopes":[],"nextAfter":null}"#
        try check(page, failure: EnrollmentTransportError.terminal, decode: EnrollmentJSONPreflight.validate)
        try check(page, failure: DeviceSessionAcquisitionError.terminal, decode: StrictCompletionJSON.validate)
        try check(page, failure: AppObservationReportError.invalidScopeResponse) {
            _ = try AppReportingScopeDecoder.decodePage($0)
        }
        try check(inventory, failure: HomebrewInventoryReportError.terminal) {
            _ = try HomebrewInventoryReportClient.decodeResult($0)
        }
        try check(containment, failure: HomebrewContainmentReportError.terminal) {
            _ = try HomebrewContainmentReportClient.decodeResult($0, for: identifier)
        }
        try check(containment, failure: HomebrewContainmentReportDeliveryError.invalidReceipt) {
            try validateHomebrewContainmentReportReceiptV1($0, executionID: identifier)
        }
    }

    private func check<Failure: Error & Equatable>(
        _ object: String, failure: Failure, decode: (Data) throws -> Void
    ) throws {
        let body = Data(object.utf8)
        let firstMember = String(object.dropFirst().prefix { $0 != "," })
        let escaped = firstMember.replacing(#""status""#, with: #""\u0073tatus""#)
            .replacing(#""protocolVersion""#, with: #""\u0070rotocolVersion""#)
        for input in [body, Data(" \t\(object)\r\n".utf8), Data(object.replacing(firstMember, with: escaped).utf8)] {
            try decode(input)
        }
        for input in [
            Data("{\(escaped),\(object.dropFirst())".utf8),
            Data([0xEF, 0xBB, 0xBF]) + body,
            Data([0xFF]) + body,
            body + body,
            Data(body.dropLast()),
        ] {
            #expect(throws: failure) { try decode(input) }
        }
    }
}
