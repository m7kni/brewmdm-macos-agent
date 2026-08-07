import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMXPC

@Suite("nonprivileged daemon status XPC contract")
struct DaemonStatusXPCTests {
    @Test("awaiting approval carries only one bounded locator presentation")
    func validatesAwaitingApprovalPresentation() throws {
        let snapshot = try BrewMDMDaemonStatusSnapshot.awaitingApproval(
            verificationURI: "https://brewmdm.uk/activate-device?code=01HJKMNP",
            locatorCode: "01HJKMNP",
            expiresAt: 1_785_751_800,
            locatorRotated: true
        )

        #expect(snapshot.state == .awaitingApproval)
        #expect(snapshot.locatorCode == "01HJKMNP")
        #expect(snapshot.locatorRotated)
        #expect(snapshot.hasNoAuthorityMaterial)
    }

    @Test("non-pending states cannot carry locator or rotation data")
    func closedStatesCarryNoPresentation() throws {
        for state in [
            BrewMDMDaemonStatusState.starting,
            .enrolled,
            .failedClosed,
        ] {
            let snapshot = BrewMDMDaemonStatusSnapshot(state: state)
            #expect(snapshot.state == state)
            #expect(snapshot.verificationURI == nil)
            #expect(snapshot.locatorCode == nil)
            #expect(snapshot.expiresAt == nil)
            #expect(!snapshot.locatorRotated)
        }
    }

    @Test(
        "rejects unbounded or malformed locator presentations",
        arguments: [
            ("http://brewmdm.uk/activate?code=01HJKMNP", "01HJKMNP", UInt64(1)),
            ("https://brewmdm.uk/activate?code=01HJKMNP", "ambiguous", UInt64(1)),
            ("https://brewmdm.uk/activate?code=01HJKMNP", "01HJKMNP", UInt64.max),
        ]
    )
    func rejectsInvalidPresentation(_ uri: String, _ code: String, _ expiry: UInt64) {
        #expect(throws: BrewMDMDaemonStatusError.invalidSnapshot) {
            try BrewMDMDaemonStatusSnapshot.awaitingApproval(
                verificationURI: uri,
                locatorCode: code,
                expiresAt: expiry,
                locatorRotated: false
            )
        }
    }

    @Test("the secure-coding bridge carries only request correlation and the snapshot")
    func secureCodingRoundTrip() throws {
        let identifier = UUID()
        let requestData = try NSKeyedArchiver.archivedData(
            withRootObject: BrewMDMDaemonStatusXPCRequest(requestIdentifier: identifier),
            requiringSecureCoding: true
        )
        let decodedRequest = try NSKeyedUnarchiver.unarchivedObject(
            ofClass: BrewMDMDaemonStatusXPCRequest.self,
            from: requestData
        )
        let request = try #require(decodedRequest)
        #expect(request.requestIdentifier == identifier)

        let snapshot = try BrewMDMDaemonStatusSnapshot.awaitingApproval(
            verificationURI: "https://brewmdm.uk/activate-device?code=01HJKMNP",
            locatorCode: "01HJKMNP",
            expiresAt: 1_785_751_800,
            locatorRotated: false
        )
        let replyData = try NSKeyedArchiver.archivedData(
            withRootObject: BrewMDMDaemonStatusXPCReply(
                requestIdentifier: identifier,
                snapshot: snapshot
            ),
            requiringSecureCoding: true
        )
        let decodedReply = try NSKeyedUnarchiver.unarchivedObject(
            ofClass: BrewMDMDaemonStatusXPCReply.self,
            from: replyData
        )
        let reply = try #require(decodedReply)
        #expect(reply.reply.snapshot == snapshot)
    }

    @Test("status details carry bounded read-only compliance and operation projections")
    func validatesStatusDetails() throws {
        let active = try BrewMDMDaemonOperationSummary(
            operationID: UUID(uuidString: "10000000-0000-4000-8000-000000000001")!,
            operation: .install,
            targetKind: .formula,
            targetIdentity: "example/tools/utility",
            state: .running,
            finishedAt: nil
        )
        let recent = try BrewMDMDaemonOperationSummary(
            operationID: UUID(uuidString: "20000000-0000-4000-8000-000000000002")!,
            operation: .uninstall,
            targetKind: .cask,
            targetIdentity: "example-suite",
            state: .succeeded,
            finishedAt: 1_785_751_900
        )
        let snapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
            lastCheckInAt: 1_785_751_800,
            compliance: .compliant,
            activeOperation: active,
            recentOperation: recent
        )

        #expect(snapshot.lastCheckInAt == 1_785_751_800)
        #expect(snapshot.compliance == .compliant)
        #expect(snapshot.activeOperation == active)
        #expect(snapshot.recentOperation == recent)
        #expect(snapshot.hasNoAuthorityMaterial)

        let replyData = try NSKeyedArchiver.archivedData(
            withRootObject: BrewMDMDaemonStatusXPCReply(
                requestIdentifier: UUID(),
                snapshot: snapshot
            ),
            requiringSecureCoding: true
        )
        let decodedReply = try NSKeyedUnarchiver.unarchivedObject(
            ofClass: BrewMDMDaemonStatusXPCReply.self,
            from: replyData
        )
        #expect(decodedReply?.snapshot == snapshot)
    }

    @Test("rejects operation summaries with unbounded targets or inconsistent termination")
    func rejectsInvalidOperationSummary() {
        let oversized = String(
            repeating: "x",
            count: Int(CommandLimitsV1.packageIdentityUtf8Bytes + 1)
        )
        #expect(throws: BrewMDMDaemonStatusError.invalidSnapshot) {
            try BrewMDMDaemonOperationSummary(
                operationID: UUID(),
                operation: .install,
                targetKind: .formula,
                targetIdentity: oversized,
                state: .running,
                finishedAt: nil
            )
        }
        #expect(throws: BrewMDMDaemonStatusError.invalidSnapshot) {
            try BrewMDMDaemonOperationSummary(
                operationID: UUID(),
                operation: .install,
                targetKind: .formula,
                targetIdentity: "example",
                state: .failed,
                finishedAt: nil
            )
        }
        #expect(throws: BrewMDMDaemonStatusError.invalidSnapshot) {
            try BrewMDMDaemonOperationSummary(
                operationID: UUID(),
                operation: .install,
                targetKind: .formula,
                targetIdentity: "example",
                state: .running,
                finishedAt: 1_785_751_900
            )
        }
    }

    @Test("rejects active and recent operation slots with the wrong lifecycle phase")
    func rejectsMismatchedOperationSlots() throws {
        let terminal = try BrewMDMDaemonOperationSummary(
            operationID: UUID(),
            operation: .upgrade,
            targetKind: .formula,
            targetIdentity: "example",
            state: .failed,
            finishedAt: 1_785_751_900
        )
        #expect(throws: BrewMDMDaemonStatusError.invalidSnapshot) {
            try BrewMDMDaemonStatusSnapshot.enrolled(
                lastCheckInAt: nil,
                compliance: .notEvaluated,
                activeOperation: terminal,
                recentOperation: nil
            )
        }
    }

    @Test("substituted and replayed replies are rejected")
    func rejectsSubstitutedReply() throws {
        let first = UUID()
        let second = UUID()
        let reply = BrewMDMDaemonStatusReply(
            requestIdentifier: first,
            snapshot: BrewMDMDaemonStatusSnapshot(state: .enrolled)
        )

        #expect(
            try BrewMDMDaemonStatusReplyValidator.validate(reply, for: first).state
                == .enrolled
        )
        #expect(throws: BrewMDMDaemonStatusClientError.replyMismatch) {
            try BrewMDMDaemonStatusReplyValidator.validate(reply, for: second)
        }
    }
}
