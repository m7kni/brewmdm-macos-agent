import BrewMDMProtocol
import Darwin
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("Homebrew containment pending-report latch")
struct HomebrewContainmentReportLatchTests {
    @Test("transport encoding preserves an explicit absent post-state")
    func transportEncodingPreservesAbsentPostState() throws {
        let report = try containmentReport(
            executionID: "20000000-0000-4000-8000-000000000000"
        )

        let bytes = try encodeHomebrewContainmentReportTransportV1(report)

        #expect(try decodeHomebrewContainmentReportV1(bytes) == report)
        #expect(String(decoding: bytes, as: UTF8.self).contains(#""postStateDigest":null"#))
    }

    @Test("an atomic pending report survives a new latch instance")
    func pendingReportSurvivesRestart() throws {
        let fixture = try ReportLatchFixture()
        let report = try containmentReport(executionID: "20000000-0000-4000-8000-000000000001")

        try fixture.latch().retain(report)

        #expect(try fixture.latch().pendingReport() == report)
    }

    @Test("capacity one rejects overwrite and retains the original report")
    func capacityOneRejectsOverwrite() throws {
        let fixture = try ReportLatchFixture()
        let original = try containmentReport(
            executionID: "20000000-0000-4000-8000-000000000002"
        )
        let replacement = try containmentReport(
            executionID: "20000000-0000-4000-8000-000000000003"
        )
        let latch = fixture.latch()
        try latch.retain(original)

        #expect(throws: HomebrewContainmentReportLatchError.occupied) {
            try latch.retain(replacement)
        }
        #expect(try latch.pendingReport() == original)
    }

    @Test("a retained origin survives a new latch instance")
    func retainedOriginSurvivesRestart() throws {
        let operationID = UUID(uuidString: "20000000-0000-4000-8000-000000000011")!
        for origin in [
            HomebrewContainmentReportOrigin.localOrScheduled,
            .remote(operationID: operationID),
        ] {
            let fixture = try ReportLatchFixture()
            let report = try containmentReport(
                executionID: "20000000-0000-4000-8000-000000000011"
            )

            try fixture.latch().retain(report, origin: origin)

            let record = try #require(try fixture.latch().pendingRecord())
            #expect(record.report == report)
            #expect(record.origin == origin)
            #expect(try fixture.latch().pendingReport() == report)
            try fixture.latch().clear(report)
            #expect(try fixture.latch().pendingRecord() == nil)
        }
    }

    @Test("a record written before origins existed reads as remote and stays clearable")
    func recordWithoutOriginReadsAsRemote() throws {
        let fixture = try ReportLatchFixture()
        let report = try containmentReport(
            executionID: "20000000-0000-4000-8000-000000000012"
        )
        try fixture.writePending(encodeHomebrewContainmentReportTransportV1(report))

        let record = try #require(try fixture.latch().pendingRecord())

        #expect(record.report == report)
        #expect(record.origin == .remote(operationID: nil))
        try fixture.latch().clear(report)
        #expect(try fixture.latch().pendingReport() == nil)
    }

    @Test("refinement keeps the origin and another execution cannot inherit it")
    func replacementBindsOriginToExecution() throws {
        let fixture = try ReportLatchFixture()
        let latch = fixture.latch()
        let reserved = try containmentReport(
            executionID: "20000000-0000-4000-8000-000000000013",
            outcome: .containmentUnknown
        )
        let refined = try containmentReport(
            executionID: "20000000-0000-4000-8000-000000000013"
        )
        let foreign = try containmentReport(
            executionID: "20000000-0000-4000-8000-000000000014"
        )
        try latch.retain(reserved, origin: .localOrScheduled)

        try latch.replace(reserved, with: refined)
        #expect(try latch.pendingRecord()?.origin == HomebrewContainmentReportOrigin.localOrScheduled)

        try latch.replace(refined, with: foreign)
        #expect(try latch.pendingRecord()?.report == foreign)
        #expect(
            try latch.pendingRecord()?.origin
                == HomebrewContainmentReportOrigin.remote(operationID: nil)
        )
    }

    @Test("capacity one holds across origins")
    func capacityOneHoldsAcrossOrigins() throws {
        let fixture = try ReportLatchFixture()
        let latch = fixture.latch()
        let original = try containmentReport(
            executionID: "20000000-0000-4000-8000-000000000015"
        )
        let other = try containmentReport(
            executionID: "20000000-0000-4000-8000-000000000016"
        )
        try latch.retain(original, origin: .localOrScheduled)

        #expect(throws: HomebrewContainmentReportLatchError.occupied) {
            try latch.retain(other, origin: .remote(operationID: nil))
        }
        #expect(try latch.pendingRecord()?.report == original)
        #expect(try latch.pendingRecord()?.origin == HomebrewContainmentReportOrigin.localOrScheduled)
    }

    @Test(arguments: [
        "brewmdm-containment-report-origin.v1 scheduled\n",
        "brewmdm-containment-report-origin.v1 remote not-a-uuid\n",
        "brewmdm-containment-report-origin.v1 remote 20000000-0000-4000-8000-00000000001A\n",
        "brewmdm-containment-report-origin.v1 local-or-scheduled",
    ])
    func malformedOriginHeaderFailsClosed(_ header: String) throws {
        let fixture = try ReportLatchFixture()
        let report = try containmentReport(
            executionID: "20000000-0000-4000-8000-000000000017"
        )
        var record = Data(header.utf8)
        record.append(try encodeHomebrewContainmentReportTransportV1(report))
        try fixture.writePending(record)

        #expect(throws: HomebrewContainmentReportLatchError.invalidState) {
            try fixture.latch().pendingRecord()
        }
    }

    @Test("a corrupt pending report fails closed")
    func corruptPendingReportFailsClosed() throws {
        let fixture = try ReportLatchFixture()
        try fixture.writePending(Data("{}".utf8))

        #expect(throws: HomebrewContainmentReportLatchError.invalidState) {
            try fixture.latch().pendingReport()
        }
    }

    @Test("a multiply linked pending report fails closed")
    func multiplyLinkedPendingReportFailsClosed() throws {
        let fixture = try ReportLatchFixture()
        let unrelated = "\(fixture.path)/unrelated"
        let pending = "\(fixture.path)/homebrew-containment-report.v1.pending"
        #expect(FileManager.default.createFile(
            atPath: unrelated,
            contents: try encoded(containmentReport(
                executionID: "20000000-0000-4000-8000-000000000004"
            ))
        ))
        guard chmod(unrelated, S_IRUSR | S_IWUSR) == 0,
              link(unrelated, pending) == 0
        else {
            throw ReportLatchTestError.unavailable
        }

        #expect(throws: HomebrewContainmentReportLatchError.invalidState) {
            try fixture.latch().pendingReport()
        }
    }

    @Test("one-shot delivery invokes an unavailable boundary once")
    func oneShotDeliveryDoesNotLoop() async throws {
        let attempts = DeliveryAttemptCounter()
        let sink = HomebrewContainmentOneShotReportSink { _ in
            await attempts.record()
            throw ReportLatchTestError.unavailable
        }

        await #expect(throws: ReportLatchTestError.unavailable) {
            try await sink.submit(containmentReport(
                executionID: "20000000-0000-4000-8000-000000000005"
            ))
        }
        #expect(await attempts.count == 1)
    }

    @Test(arguments: ["committed", "replayed"])
    func exactReceiptStatusAllowsLatchClearance(_ status: String) throws {
        let executionID = "20000000-0000-4000-8000-000000000006"
        let receipt = Data(
            #"{"status":"\#(status)","receipt":{"executionId":"\#(executionID)","acceptedAt":"2026-08-05T10:11:12.123Z","complianceStatus":"compliant"}}"#.utf8
        )

        let projection = try validateHomebrewContainmentReportReceiptV1(
            receipt,
            executionID: executionID
        )
        #expect(projection.acceptedAt == 1_785_924_672)
        #expect(projection.compliance == .compliant)
        #expect(projection.outcome == nil)
    }

    @Test("receipt outcome is optional, closed, and preserved")
    func validatesOptionalClosedReceiptOutcome() throws {
        let executionID = "20000000-0000-4000-8000-000000000009"
        let present = Data(
            #"{"status":"committed","receipt":{"executionId":"\#(executionID)","acceptedAt":"2026-08-05T10:11:12Z","complianceStatus":"non-compliant","outcome":"containment-breach"}}"#.utf8
        )
        let absent = Data(
            #"{"status":"committed","receipt":{"executionId":"\#(executionID)","acceptedAt":"2026-08-05T10:11:12Z","complianceStatus":"non-compliant"}}"#.utf8
        )
        let unknown = Data(
            #"{"status":"committed","receipt":{"executionId":"\#(executionID)","acceptedAt":"2026-08-05T10:11:12Z","complianceStatus":"non-compliant","outcome":"unknown"}}"#.utf8
        )

        #expect(try validateHomebrewContainmentReportReceiptV1(present, executionID: executionID).outcome == .containmentBreach)
        #expect(try validateHomebrewContainmentReportReceiptV1(absent, executionID: executionID).outcome == nil)
        #expect(throws: HomebrewContainmentReportDeliveryError.invalidReceipt) {
            try validateHomebrewContainmentReportReceiptV1(unknown, executionID: executionID)
        }
    }

    @Test("duplicate or cross-execution receipt evidence cannot clear the latch")
    func ambiguousReceiptCannotClearLatch() {
        let executionID = "20000000-0000-4000-8000-000000000007"
        let duplicate = Data(
            #"{"status":"committed","status":"replayed","receipt":{"executionId":"\#(executionID)","acceptedAt":"2026-08-05T10:11:12Z","complianceStatus":"compliant"}}"#.utf8
        )
        let crossExecution = Data(
            #"{"status":"committed","receipt":{"executionId":"20000000-0000-4000-8000-000000000008","acceptedAt":"2026-08-05T10:11:12Z","complianceStatus":"compliant"}}"#.utf8
        )

        #expect(throws: HomebrewContainmentReportDeliveryError.invalidReceipt) {
            try validateHomebrewContainmentReportReceiptV1(
                duplicate,
                executionID: executionID
            )
        }
        #expect(throws: HomebrewContainmentReportDeliveryError.invalidReceipt) {
            try validateHomebrewContainmentReportReceiptV1(
                crossExecution,
                executionID: executionID
            )
        }
    }

    private func containmentReport(
        executionID: String,
        outcome: HomebrewContainmentOutcomeV1 = .targetDenied
    ) throws -> HomebrewContainmentReportV1 {
        let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            Data(repeating: 0x41, count: Int(HomebrewContainmentReportV1Limits.digestBytes))
        )
        let report = HomebrewContainmentReportV1(
            executionId: executionID,
            operation: .install,
            target: HomebrewPackageReferenceV1(
                kind: .formula,
                identity: "homebrew/core/git"
            ),
            effectiveRevision: 1,
            authenticatedEnvelopeDigest: digest,
            planDigest: digest,
            preStateDigest: digest,
            postStateDigest: nil,
            outcome: outcome,
            unexpectedChanges: []
        )
        _ = try buildHomebrewContainmentReportBytesV1(report)
        return report
    }

    private func encoded(_ report: HomebrewContainmentReportV1) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(report)
    }
}

private actor DeliveryAttemptCounter {
    private(set) var count = 0

    func record() {
        count += 1
    }
}

private final class ReportLatchFixture: @unchecked Sendable {
    let path: String

    init() throws {
        path = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(
                path: "brewmdm-containment-latch-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
            .path
        try FileManager.default.createDirectory(
            atPath: path,
            withIntermediateDirectories: false
        )
        guard chown(path, geteuid(), getegid()) == 0,
              chmod(path, S_IRWXU) == 0
        else {
            throw ReportLatchTestError.unavailable
        }
    }

    func latch() -> DarwinHomebrewContainmentReportLatch {
        DarwinHomebrewContainmentReportLatch(
            testDirectory: path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
    }

    func writePending(_ data: Data) throws {
        let record = "\(path)/homebrew-containment-report.v1.pending"
        guard FileManager.default.createFile(atPath: record, contents: data),
              chmod(record, S_IRUSR | S_IWUSR) == 0
        else {
            throw ReportLatchTestError.unavailable
        }
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }
}

private enum ReportLatchTestError: Error {
    case unavailable
}
