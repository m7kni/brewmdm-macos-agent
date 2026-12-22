import BrewMDMBuild
import BrewMDMProtocol
import Foundation
import Security
import Synchronization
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
        #expect(snapshot.buildVariant == BrewMDMAgentBuild.variant)
        #expect(snapshot.hasNoAuthorityMaterial)
    }

    @Test("non-pending states cannot carry locator or rotation data")
    func closedStatesCarryNoPresentation() throws {
        for state in [
            BrewMDMDaemonStatusState.starting,
            .notConfigured,
            .enrolled,
            .failedClosed,
        ] {
            let snapshot = BrewMDMDaemonStatusSnapshot(state: state)
            #expect(snapshot.state == state)
            #expect(snapshot.verificationURI == nil)
            #expect(snapshot.locatorCode == nil)
            #expect(snapshot.expiresAt == nil)
            #expect(!snapshot.locatorRotated)
            #expect(snapshot.endpointLogStream == .statusUnavailable)
            #expect(snapshot.endpointLogStream.deliveryHealth == .healthy)
            #expect(snapshot.endpointLogStream.lastAcknowledgedSequence == 0)
        }
    }

    @Test("endpoint log stream status round-trips its closed state, health and acknowledgement")
    func endpointLogStreamStatusRoundTrips() throws {
        let statuses = [
            BrewMDMDaemonEndpointLogStreamStatus.disabled,
            .neverConfigured,
            .constructionFailed,
            .statusUnavailable,
            try BrewMDMDaemonEndpointLogStreamStatus(
                state: .enabled,
                expiresAt: 1_785_751_800,
                deliveryHealth: .transportRetrying,
                lastAcknowledgedSequence: 42
            ),
            try BrewMDMDaemonEndpointLogStreamStatus(
                state: .expired,
                expiresAt: 1_785_751_700,
                deliveryHealth: .terminalRefusal,
                lastAcknowledgedSequence: UInt64.max
            ),
        ]

        for status in statuses {
            let snapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
                lastCheckInAt: nil,
                compliance: .notEvaluated,
                activeOperation: nil,
                recentOperation: nil,
                endpointLogStream: status
            )
            let data = try NSKeyedArchiver.archivedData(
                withRootObject: BrewMDMDaemonStatusXPCReply(
                    requestIdentifier: UUID(),
                    snapshot: snapshot
                ),
                requiringSecureCoding: true
            )
            let decoded = try NSKeyedUnarchiver.unarchivedObject(
                ofClass: BrewMDMDaemonStatusXPCReply.self,
                from: data
            )
            #expect(decoded?.snapshot.endpointLogStream == status)
            #expect(
                decoded?.snapshot.endpointLogStream.lastAcknowledgedSequenceString
                  == status.lastAcknowledgedSequenceString
            )
        }
    }

    @Test("organisational approval provenance round-trips without authority material")
    func organisationalApprovalProvenanceRoundTrips() throws {
        let snapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
            lastCheckInAt: nil,
            compliance: .notEvaluated,
            activeOperation: nil,
            recentOperation: nil,
            enrollmentApprovalSource: .organisationalAuthorisation
        )
        let data = try NSKeyedArchiver.archivedData(
            withRootObject: BrewMDMDaemonStatusXPCReply(
                requestIdentifier: UUID(),
                snapshot: snapshot
            ),
            requiringSecureCoding: true
        )
        let decoded = try NSKeyedUnarchiver.unarchivedObject(
            ofClass: BrewMDMDaemonStatusXPCReply.self,
            from: data
        )

        #expect(decoded?.snapshot.enrollmentApprovalSource == .organisationalAuthorisation)
        #expect(decoded?.snapshot.hasNoAuthorityMaterial == true)
        #expect(!String(decoding: data, as: UTF8.self).contains("preAuthorization"))
    }

    @Test("awaiting approval round-trips the supplied endpoint-log status")
    func awaitingApprovalEndpointLogStatusRoundTrips() throws {
        let snapshot = try BrewMDMDaemonStatusSnapshot.awaitingApproval(
            verificationURI: "https://brewmdm.uk/activate-device?code=01HJKMNP",
            locatorCode: "01HJKMNP",
            expiresAt: 1_785_751_800,
            locatorRotated: false,
            endpointLogStream: .statusUnavailable
        )
        let data = try NSKeyedArchiver.archivedData(
            withRootObject: BrewMDMDaemonStatusXPCReply(
                requestIdentifier: UUID(),
                snapshot: snapshot
            ),
            requiringSecureCoding: true
        )

        let decoded = try NSKeyedUnarchiver.unarchivedObject(
            ofClass: BrewMDMDaemonStatusXPCReply.self,
            from: data
        )

        #expect(decoded?.snapshot.endpointLogStream == .statusUnavailable)
    }

    @Test("endpoint log stream status accepts every closed delivery health state")
    func endpointLogStreamHealthRoundTrips() throws {
        for health in [
            EndpointLogDeliveryHealthStateV1.healthy,
            .authenticationUnavailable,
            .transportRetrying,
            .signingUnavailable,
            .terminalRefusal,
            .backpressure,
        ] {
            let status = try BrewMDMDaemonEndpointLogStreamStatus(
                state: .enabled,
                expiresAt: 1_785_751_800,
                deliveryHealth: health,
                lastAcknowledgedSequence: 7
            )
            let snapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
                lastCheckInAt: nil,
                compliance: .notEvaluated,
                activeOperation: nil,
                recentOperation: nil,
                endpointLogStream: status
            )
            let data = try NSKeyedArchiver.archivedData(
                withRootObject: BrewMDMDaemonStatusXPCReply(
                    requestIdentifier: UUID(),
                    snapshot: snapshot
                ),
                requiringSecureCoding: true
            )
            let decoded = try NSKeyedUnarchiver.unarchivedObject(
                ofClass: BrewMDMDaemonStatusXPCReply.self,
                from: data
            )
            #expect(decoded?.snapshot.endpointLogStream.deliveryHealth == health)
        }
    }

    @Test("endpoint log stream status rejects inconsistent expiry and unvalidated sequence values")
    func rejectsInvalidEndpointLogStreamStatus() {
        #expect(throws: BrewMDMDaemonStatusError.invalidSnapshot) {
            try BrewMDMDaemonEndpointLogStreamStatus(state: .disabled, expiresAt: 1)
        }
        #expect(throws: BrewMDMDaemonStatusError.invalidSnapshot) {
            try BrewMDMDaemonEndpointLogStreamStatus(state: .enabled)
        }
        #expect(throws: BrewMDMDaemonStatusError.invalidSnapshot) {
            try BrewMDMDaemonEndpointLogStreamStatus(
                state: .expired,
                expiresAt: DeviceEnrollmentCommitmentV1Limits.maximumUnixSeconds + 1
            )
        }
    }

    @Test("secure coding rejects unknown endpoint log stream values and inconsistent state")
    func rejectsInvalidEndpointLogStreamCoding() throws {
        #expect(
            try decodeRawStatusReply(
                streamState: "unknown"
            ) == nil
        )
        #expect(
            try decodeRawStatusReply(
                deliveryHealth: "unknown"
            ) == nil
        )
        #expect(
            try decodeRawStatusReply(
                streamState: "disabled",
                streamExpiry: 1
            ) == nil
        )
        #expect(
            try decodeRawStatusReply(
                streamState: "enabled"
            ) == nil
        )
        #expect(
            try decodeRawStatusReply(
                acknowledgedSequence: "01"
            ) == nil
        )
        #expect(
            try decodeRawStatusReply(
                acknowledgedSequence: "18446744073709551616"
            ) == nil
        )
        #expect(
            try decodeRawStatusReply(
                streamState: "enabled",
                streamExpiryNumber: NSNumber(value: true)
            ) == nil
        )
    }

    @Test("enrolled non-convergence carries one closed blocking reason across XPC")
    func enrolledNonConvergenceRoundTrips() throws {
        for reason in [
            BrewMDMDaemonBlockingReason.policyTrustUnavailable,
            .policyAuthorityChanged,
        ] {
            let snapshot = try BrewMDMDaemonStatusSnapshot.notConverging(reason: reason)

            #expect(snapshot.state == .enrolledNotConverging)
            #expect(snapshot.blockingReason == reason)
            #expect(snapshot.hasNoAuthorityMaterial)

            let replyData = try NSKeyedArchiver.archivedData(
                withRootObject: BrewMDMDaemonStatusXPCReply(
                    requestIdentifier: UUID(),
                    snapshot: snapshot
                ),
                requiringSecureCoding: true
            )
            let decoded = try NSKeyedUnarchiver.unarchivedObject(
                ofClass: BrewMDMDaemonStatusXPCReply.self,
                from: replyData
            )
            #expect(decoded?.snapshot == snapshot)
        }
    }

    @Test("not configured crosses XPC as its own closed state")
    func notConfiguredRoundTrips() throws {
        #expect(BrewMDMDaemonStatusState.notConfigured.rawValue == "not-configured")
        let identifier = UUID()
        let snapshot = BrewMDMDaemonStatusSnapshot(state: .notConfigured)
        let replyData = try NSKeyedArchiver.archivedData(
            withRootObject: BrewMDMDaemonStatusXPCReply(requestIdentifier: identifier, snapshot: snapshot),
            requiringSecureCoding: true
        )
        let decodedReply = try NSKeyedUnarchiver.unarchivedObject(
            ofClass: BrewMDMDaemonStatusXPCReply.self,
            from: replyData
        )
        let reply = try #require(decodedReply)
        #expect(reply.snapshot.state == .notConfigured)
        #expect(reply.reply.snapshot == snapshot)
    }

    @Test("ordinary enrolled status cannot carry a blocking reason")
    func blockingReasonIsStateBound() throws {
        let snapshot = BrewMDMDaemonStatusSnapshot(state: .enrolled)
        #expect(snapshot.blockingReason == nil)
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
        #expect(reply.snapshot.buildVariant == BrewMDMAgentBuild.variant)
    }

    @Test("status XPC carries the bounded administrator contact projection")
    func administratorContactRoundTrips() throws {
        let contact = BrewMDMDaemonAdministratorContact(email: "it-support@example.com")
        let snapshot = try BrewMDMDaemonStatusSnapshot.status(
            state: .enrolled,
            lastCheckInAt: nil,
            compliance: .notEvaluated,
            activeOperation: nil,
            recentOperation: nil,
            administratorContact: contact
        )
        let data = try NSKeyedArchiver.archivedData(
            withRootObject: BrewMDMDaemonStatusXPCReply(
                requestIdentifier: UUID(),
                snapshot: snapshot
            ),
            requiringSecureCoding: true
        )

        let archivedReply = try NSKeyedUnarchiver.unarchivedObject(
            ofClass: BrewMDMDaemonStatusXPCReply.self,
            from: data
        )
        let decoded = try #require(archivedReply)
        #expect(decoded.snapshot.administratorContact == contact)
    }

    @Test("status XPC round-trips optional containment outcomes and rejects unknown raw values")
    func containmentOutcomeRoundTripsAndRejectsUnknownRawValue() throws {
        let snapshot = try BrewMDMDaemonStatusSnapshot.enrolled(lastCheckInAt: nil, compliance: .nonCompliant, complianceOutcome: .containmentBreach, activeOperation: nil, recentOperation: nil)
        let data = try NSKeyedArchiver.archivedData(withRootObject: BrewMDMDaemonStatusXPCReply(requestIdentifier: UUID(), snapshot: snapshot), requiringSecureCoding: true)
        #expect(try NSKeyedUnarchiver.unarchivedObject(ofClass: BrewMDMDaemonStatusXPCReply.self, from: data)?.snapshot.complianceOutcome == .containmentBreach)

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.encode(UUID() as NSUUID, forKey: "requestIdentifier")
        archiver.encode(BrewMDMAgentBuild.variant.rawValue as NSString, forKey: "buildVariant")
        archiver.encode(BrewMDMDaemonStatusState.enrolled.rawValue as NSString, forKey: "state")
        archiver.encode(BrewMDMDaemonComplianceState.nonCompliant.rawValue as NSString, forKey: "compliance")
        archiver.encode("unknown" as NSString, forKey: "complianceOutcome")
        archiver.encode(0, forKey: "operationHistory.count")
        archiver.encode(0, forKey: "installedVersions.count")
        archiver.finishEncoding()
        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData)
        defer { unarchiver.finishDecoding() }
        #expect(BrewMDMDaemonStatusXPCReply(coder: unarchiver) == nil)
    }

    @Test("status details carry bounded read-only compliance and operation projections")
    func validatesStatusDetails() throws {
        let active = try BrewMDMDaemonOperationSummary(
            presentationID: UUID(uuidString: "10000000-0000-4000-8000-000000000001")!,
            operation: .install,
            targetKind: .formula,
            targetIdentity: "example/tools/utility",
            state: .running,
            finishedAt: nil
        )
        let recent = try BrewMDMDaemonOperationSummary(
            presentationID: UUID(uuidString: "20000000-0000-4000-8000-000000000002")!,
            operation: .uninstall,
            targetKind: .cask,
            targetIdentity: "example-suite",
            state: .succeeded,
            finishedAt: 1_785_751_900
        )
        let installed = try BrewMDMDaemonInstalledVersion(
            kind: .formula,
            identity: "homebrew/core/example",
            version: "1.2.3"
        )
        let snapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
            lastCheckInAt: 1_785_751_800,
            compliance: .compliant,
            activeOperation: active,
            recentOperation: recent,
            operationHistory: [recent],
            installedVersions: [installed]
        )

        #expect(snapshot.lastCheckInAt == 1_785_751_800)
        #expect(snapshot.compliance == .compliant)
        #expect(snapshot.activeOperation == active)
        #expect(snapshot.recentOperation == recent)
        #expect(snapshot.operationHistory == [recent])
        #expect(snapshot.installedVersions == [installed])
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

    @Test("installed version projections enforce generated cardinality and UTF-8 limits")
    func validatesInstalledVersionLimits() throws {
        #expect(throws: BrewMDMDaemonStatusError.invalidSnapshot) {
            try BrewMDMDaemonInstalledVersion(
                kind: .formula,
                identity: "homebrew/core/example",
                version: String(repeating: "é", count: Int(CompanionAppRuntimeLimitsV1.installedVersionStringBytes))
            )
        }
        let entry = try BrewMDMDaemonInstalledVersion(
            kind: .formula, identity: "homebrew/core/example", version: "1"
        )
        #expect(throws: BrewMDMDaemonStatusError.invalidSnapshot) {
            try BrewMDMDaemonStatusSnapshot.enrolled(
                lastCheckInAt: nil, compliance: .notEvaluated, activeOperation: nil,
                recentOperation: nil,
                installedVersions: Array(repeating: entry, count: Int(CompanionAppRuntimeLimitsV1.installedVersionEntryCount + 1))
            )
        }
    }

    @Test("rejects operation history beyond the generated retention bound")
    func rejectsUnboundedOperationHistory() throws {
        let terminal = try BrewMDMDaemonOperationSummary(
            presentationID: UUID(), operation: .install, targetKind: .formula,
            targetIdentity: "example", state: .succeeded, finishedAt: 1
        )
        #expect(throws: BrewMDMDaemonStatusError.invalidSnapshot) {
            try BrewMDMDaemonStatusSnapshot.enrolled(
                lastCheckInAt: nil, compliance: .notEvaluated, activeOperation: nil,
                recentOperation: terminal,
                operationHistory: Array(repeating: terminal, count: Int(CompanionAppRuntimeLimitsV1.operationHistoryEntryCount + 1))
            )
        }
    }

    @Test("rejects operation summaries with unbounded targets or inconsistent termination")
    func rejectsInvalidOperationSummary() {
        let oversized = String(
            repeating: "x",
            count: Int(CommandLimitsV1.packageIdentityUtf8Bytes + 1)
        )
        #expect(throws: BrewMDMDaemonStatusError.invalidSnapshot) {
            try BrewMDMDaemonOperationSummary(
                presentationID: UUID(),
                operation: .install,
                targetKind: .formula,
                targetIdentity: oversized,
                state: .running,
                finishedAt: nil
            )
        }
        #expect(throws: BrewMDMDaemonStatusError.invalidSnapshot) {
            try BrewMDMDaemonOperationSummary(
                presentationID: UUID(),
                operation: .install,
                targetKind: .formula,
                targetIdentity: "example",
                state: .failed,
                finishedAt: nil
            )
        }
        #expect(throws: BrewMDMDaemonStatusError.invalidSnapshot) {
            try BrewMDMDaemonOperationSummary(
                presentationID: UUID(),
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
            presentationID: UUID(),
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

    @Test("self-install XPC carries package intent but no caller-supplied requester authority")
    func selfInstallRequestIsIntentOnly() throws {
        let identifier = UUID()
        let request = BrewMDMDaemonSelfInstallXPCRequest(
            requestIdentifier: identifier,
            packageKind: .formula,
            packageIdentity: "homebrew/core/tree"
        )
        let archived = try NSKeyedArchiver.archivedData(
            withRootObject: request,
            requiringSecureCoding: true
        )
        let unarchived = try NSKeyedUnarchiver.unarchivedObject(
            ofClass: BrewMDMDaemonSelfInstallXPCRequest.self,
            from: archived
        )
        let decoded = try #require(unarchived)

        #expect(decoded.requestIdentifier == identifier)
        #expect(decoded.packageKind == .formula)
        #expect(decoded.packageIdentity == "homebrew/core/tree")
        #expect(Mirror(reflecting: decoded).children.map(\.label).compactMap { $0 }.sorted() == [
            "packageIdentity", "packageKind", "requestIdentifier",
        ])
    }

    @Test("only a mutation-authorized companion request reaches the server submitter")
    func selfInstallRequiresCompanionIdentityAndDerivesRequester() async throws {
        let operationIdentifier = UUID()
        let submitter = RecordingSelfInstallSubmitter(
            result: .accepted(operationIdentifier: operationIdentifier)
        )
        let peer = BrewMDMTrustedPeerIdentity(
            effectiveUserIdentifier: 502,
            effectiveGroupIdentifier: 20,
            processIdentifier: 123,
            auditSessionIdentifier: 77
        )
        let request = BrewMDMDaemonSelfInstallXPCRequest(
            requestIdentifier: UUID(),
            packageKind: .formula,
            packageIdentity: "homebrew/core/tree"
        )

        let denied = BrewMDMDaemonStatusService(
            provider: FixedDaemonStatusProvider(),
            selfInstallSubmitter: submitter,
            peer: peer,
            permitsSelfInstall: false
        )
        let deniedReply = await selfInstallReply(from: denied, request: request)
        #expect(deniedReply.outcome == .denied)
        #expect(await submitter.recorded().isEmpty)

        let permitted = BrewMDMDaemonStatusService(
            provider: FixedDaemonStatusProvider(),
            selfInstallSubmitter: submitter,
            peer: peer,
            permitsSelfInstall: true
        )
        let acceptedReply = await selfInstallReply(from: permitted, request: request)
        #expect(acceptedReply.outcome == .accepted)
        #expect(acceptedReply.operationIdentifier == operationIdentifier)
        let submissions = await submitter.recorded()
        #expect(submissions.count == 1)
        #expect(submissions.first?.requestIdentifier == request.requestIdentifier)
        #expect(submissions.first?.packageKind == .formula)
        #expect(submissions.first?.packageIdentity == "homebrew/core/tree")
        #expect(submissions.first?.localUser == BrewMDMLocalMacOSUser(
            uid: 502,
            auditSessionID: 77
        ))
    }

    @Test("self-install reply correlation and closed outcomes fail closed")
    func selfInstallReplyValidation() throws {
        let requestIdentifier = UUID()
        let operationIdentifier = UUID()
        let accepted = BrewMDMDaemonSelfInstallXPCReply(
            requestIdentifier: requestIdentifier,
            outcome: .accepted,
            operationIdentifier: operationIdentifier
        )
        #expect(
            try BrewMDMDaemonSelfInstallReplyValidator.validate(
                accepted,
                for: requestIdentifier
            ) == operationIdentifier
        )
        #expect(throws: BrewMDMDaemonSelfInstallClientError.replyMismatch) {
            try BrewMDMDaemonSelfInstallReplyValidator.validate(accepted, for: UUID())
        }
        let denied = BrewMDMDaemonSelfInstallXPCReply(
            requestIdentifier: requestIdentifier,
            outcome: .denied,
            operationIdentifier: nil
        )
        #expect(throws: BrewMDMDaemonSelfInstallClientError.denied) {
            try BrewMDMDaemonSelfInstallReplyValidator.validate(denied, for: requestIdentifier)
        }
    }

    @Test("round-trips upgrade deferral summaries and allows cask upgrades while rejecting cask installs")
    func roundTripsUpgradeDeferralsAndCaskUpgradeSummary() throws {
        let caskUpgrade = try BrewMDMDaemonOperationSummary(
            presentationID: UUID(uuidString: "30000000-0000-4000-8000-000000000003")!,
            operation: .upgrade,
            targetKind: .cask,
            targetIdentity: "homebrew/cask/fixture-editor",
            state: .running,
            finishedAt: nil
        )
        #expect(throws: BrewMDMDaemonStatusError.invalidSnapshot) {
            try BrewMDMDaemonOperationSummary(
                presentationID: UUID(),
                operation: .install,
                targetKind: .cask,
                targetIdentity: "homebrew/cask/fixture-editor",
                state: .running,
                finishedAt: nil
            )
        }

        let deferral = try BrewMDMDaemonUpgradeDeferralSummary(
            presentationID: UUID(uuidString: "40000000-0000-4000-8000-000000000004")!,
            targetKind: .cask,
            targetIdentity: "homebrew/cask/fixture-editor",
            targetVersion: "2.1.0",
            state: .deferredBlockingProcess,
            deadlineDisposition: .notReached,
            deadlineAt: 1_800_086_400,
            deferralCount: 3,
            observedBlockingProcessCount: 1,
            nextEvaluationAt: 1_800_000_060,
            notificationGraceEndsAt: nil,
            observedAt: 1_800_000_000
        )
        #expect(throws: BrewMDMDaemonStatusError.invalidSnapshot) {
            try BrewMDMDaemonUpgradeDeferralSummary(
                presentationID: UUID(),
                targetKind: .cask,
                targetIdentity: "homebrew/cask/fixture-editor",
                targetVersion: "2.1.0",
                state: .deadlineForced,
                deadlineDisposition: .notReached,
                deadlineAt: 1_800_086_400,
                observedAt: 1_800_000_000
            )
        }
        #expect(throws: BrewMDMDaemonStatusError.invalidSnapshot) {
            try BrewMDMDaemonUpgradeDeferralSummary(
                presentationID: UUID(),
                targetKind: .cask,
                targetIdentity: "homebrew/cask/fixture-editor",
                targetVersion: "2.1.0",
                state: .deadlineForced,
                deadlineDisposition: .forced,
                deadlineAt: nil,
                observedAt: 1_800_000_000
            )
        }

        let snapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
            lastCheckInAt: 1_800_000_000,
            compliance: .compliant,
            activeOperation: caskUpgrade,
            recentOperation: nil,
            upgradeDeferrals: [deferral]
        )
        let archived = try NSKeyedArchiver.archivedData(
            withRootObject: BrewMDMDaemonStatusXPCReply(
                requestIdentifier: UUID(),
                snapshot: snapshot
            ),
            requiringSecureCoding: true
        )
        let decoded = try NSKeyedUnarchiver.unarchivedObject(
            ofClass: BrewMDMDaemonStatusXPCReply.self,
            from: archived
        )
        #expect(decoded?.snapshot == snapshot)
        #expect(decoded?.snapshot.upgradeDeferrals == [deferral])
    }
}

private struct FixedDaemonStatusProvider: BrewMDMDaemonStatusProviding {
    func daemonStatus() -> BrewMDMDaemonStatusSnapshot {
        BrewMDMDaemonStatusSnapshot(state: .enrolled)
    }
}

private func decodeRawStatusReply(
    streamState: String = BrewMDMDaemonEndpointLogStreamState.disabled.rawValue,
    streamExpiry: UInt64? = nil,
    streamExpiryNumber: NSNumber? = nil,
    deliveryHealth: String = EndpointLogDeliveryHealthStateV1.healthy.rawValue,
    acknowledgedSequence: String = "0"
) throws -> BrewMDMDaemonStatusXPCReply? {
    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    archiver.encode(UUID() as NSUUID, forKey: "requestIdentifier")
    archiver.encode(BrewMDMAgentBuild.variant.rawValue as NSString, forKey: "buildVariant")
    archiver.encode(BrewMDMDaemonStatusState.enrolled.rawValue as NSString, forKey: "state")
    archiver.encode(BrewMDMDaemonComplianceState.notEvaluated.rawValue as NSString, forKey: "compliance")
    archiver.encode(0, forKey: "operationHistory.count")
    archiver.encode(0, forKey: "installedVersions.count")
    archiver.encode(streamState as NSString, forKey: "endpointLogStream.state")
    archiver.encode(deliveryHealth as NSString, forKey: "endpointLogStream.deliveryHealth")
    archiver.encode(acknowledgedSequence as NSString, forKey: "endpointLogStream.lastAcknowledgedSequence")
    if let streamExpiryNumber {
        archiver.encode(streamExpiryNumber, forKey: "endpointLogStream.expiresAt")
    } else if let streamExpiry {
        archiver.encode(NSNumber(value: streamExpiry), forKey: "endpointLogStream.expiresAt")
    }
    archiver.finishEncoding()
    let unarchiver = try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData)
    defer { unarchiver.finishDecoding() }
    return BrewMDMDaemonStatusXPCReply(coder: unarchiver)
}

private actor RecordingSelfInstallSubmitter: BrewMDMDaemonSelfInstallSubmitting {
    private let result: BrewMDMDaemonSelfInstallResult
    private var submissions: [BrewMDMDaemonSelfInstallSubmission] = []

    init(result: BrewMDMDaemonSelfInstallResult) {
        self.result = result
    }

    func submitSelfInstall(
        _ submission: BrewMDMDaemonSelfInstallSubmission
    ) async -> BrewMDMDaemonSelfInstallResult {
        submissions.append(submission)
        return result
    }

    func recorded() -> [BrewMDMDaemonSelfInstallSubmission] { submissions }
}

private func selfInstallReply(
    from service: BrewMDMDaemonStatusService,
    request: BrewMDMDaemonSelfInstallXPCRequest
) async -> SelfInstallReplyValue {
    await withCheckedContinuation { continuation in
        service.selfInstall(request) { reply in
            continuation.resume(returning: SelfInstallReplyValue(
                outcome: reply.outcome,
                operationIdentifier: reply.operationIdentifier
            ))
        }
    }
}

private struct SelfInstallReplyValue: Sendable {
    let outcome: BrewMDMDaemonSelfInstallXPCOutcome
    let operationIdentifier: UUID?
}

private final class SingleShotResumeGate: Sendable {
    private let resumed = Mutex(false)

    func claim() -> Bool {
        resumed.withLock { alreadyResumed in
            guard !alreadyResumed else { return false }
            alreadyResumed = true
            return true
        }
    }
}

private func currentProcessDesignatedRequirement() throws -> String {
    var selfCode: SecCode?
    try #require(SecCodeCopySelf(SecCSFlags(), &selfCode) == errSecSuccess)
    let code = try #require(selfCode)
    var staticCode: SecStaticCode?
    try #require(SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode) == errSecSuccess)
    let executable = try #require(staticCode)
    var requirement: SecRequirement?
    try #require(
        SecCodeCopyDesignatedRequirement(executable, SecCSFlags(), &requirement) == errSecSuccess
    )
    let designatedRequirement = try #require(requirement)
    var requirementString: CFString?
    try #require(
        SecRequirementCopyString(designatedRequirement, SecCSFlags(), &requirementString)
            == errSecSuccess
    )
    return try #require(requirementString) as String
}

@Suite("daemon status XPC signing requirements")
struct DaemonStatusPeerTests {
    @Test("a signed loopback peer gets only its selected role and CLI still needs a local account")
    func roleMatchesSender() async throws {
        let sender = try currentProcessDesignatedRequirement()
        let other = try unrelatedRequirement()
        let allowed = "(\(sender)) or (\(other))"
        let companion = DaemonStatusPeerPolicy(allowedClients: allowed, companion: sender, cli: other)
        let appResult = await statusCall(companion)
        #expect(appResult == StatusCall(.reply, .companion, calls: 1))

        var cli = DaemonStatusPeerPolicy(allowedClients: allowed, companion: other, cli: sender)
        // The listener and client run under the same UID in this fixture.
        // A real connection from the service account gets read-only access.
        let serviceResult = await statusCall(cli)
        #expect(serviceResult == StatusCall(.reply, .readOnly, calls: 1))
        cli.allowsLocalHomebrew = { _ in true }
        let cliResult = await statusCall(cli)
        #expect(cliResult == StatusCall(.reply, .cli, calls: 1))

        var unavailable = companion
        unavailable.matchesCandidate = { _, _ in false }
        let statusResult = await statusCall(unavailable)
        #expect(statusResult == StatusCall(.reply, .readOnly, calls: 1))
    }

    @Test("XPC refuses a stale role match before dispatch even when the sender is on the allowlist")
    func staleCandidateRefused() async throws {
        let sender = try currentProcessDesignatedRequirement()
        let other = try unrelatedRequirement()
        let allowed = "(\(sender)) or (\(other))"
        // Model the PID lookup observing a different client. The requester,
        // XPC signing enforcement and daemon dispatch are all real.
        var app = DaemonStatusPeerPolicy(allowedClients: allowed, companion: other, cli: sender)
        app.matchesCandidate = { _, candidate in candidate == other }
        let appResult = await statusCall(app)
        #expect(appResult == StatusCall(.refused, .companion, calls: 0))

        var cli = DaemonStatusPeerPolicy(allowedClients: allowed, companion: sender, cli: other)
        cli.matchesCandidate = { _, candidate in candidate == other }
        cli.allowsLocalHomebrew = { _ in true }
        let cliResult = await statusCall(cli)
        #expect(cliResult == StatusCall(.refused, .cli, calls: 0))
    }

    @Test("a matching role cannot expand the allowlist and read-only connections also need admission")
    func disallowedSenderRefused() async throws {
        let sender = try currentProcessDesignatedRequirement()
        let other = try unrelatedRequirement()
        let app = DaemonStatusPeerPolicy(allowedClients: other, companion: sender, cli: nil)
        let appResult = await statusCall(app)
        #expect(appResult == StatusCall(.refused, .companion, calls: 0))

        let readOnly = DaemonStatusPeerPolicy(allowedClients: other, companion: nil, cli: nil)
        let statusResult = await statusCall(readOnly)
        #expect(statusResult == StatusCall(.refused, .readOnly, calls: 0))
    }

    @Test("conflicting roles and malformed requirements refuse before exporting a service")
    func invalidPolicyRefused() async throws {
        let sender = try currentProcessDesignatedRequirement()
        let conflict = DaemonStatusPeerPolicy(allowedClients: sender, companion: sender, cli: sender)
        let conflictResult = await statusCall(conflict)
        #expect(conflictResult == StatusCall(.refused, nil, calls: 0))
        let invalid = DaemonStatusPeerPolicy(allowedClients: "invalid (", companion: nil, cli: nil)
        let invalidResult = await statusCall(invalid)
        #expect(invalidResult == StatusCall(.refused, nil, calls: 0))
    }

    private func unrelatedRequirement() throws -> String {
        try BrewMDMCodeSigningIdentity(
            teamIdentifier: "ABCDE12345",
            bundleIdentifier: "uk.brewmdm.test.unrelated-peer"
        ).designatedRequirement
    }
}

private struct StatusCall: Sendable, Equatable {
    enum Outcome: Equatable, Sendable { case reply, refused, unexpected, timedOut }
    enum Role: Equatable, Sendable { case readOnly, companion, cli, conflict }

    let outcome: Outcome
    let role: Role?
    let calls: Int

    init(_ outcome: Outcome, _ role: Role?, calls: Int) {
        self.outcome = outcome
        self.role = role
        self.calls = calls
    }
}

private final class LoopbackStatusProvider: BrewMDMDaemonStatusProviding {
    let exportedRole = Mutex<StatusCall.Role?>(nil)
    let calls = Mutex(0)

    func daemonStatus() -> BrewMDMDaemonStatusSnapshot {
        calls.withLock { $0 += 1 }
        return BrewMDMDaemonStatusSnapshot(state: .enrolled)
    }
}

private func statusCall(_ policy: DaemonStatusPeerPolicy) async -> StatusCall {
    let provider = LoopbackStatusProvider()
    let listener = NSXPCListener.anonymous()
    let server = BrewMDMDaemonStatusListener(listener: listener, policy: policy) { _, companion, cli in
        provider.exportedRole.withLock { role in
            switch (companion, cli) {
            case (true, true): role = .conflict
            case (true, false): role = .companion
            case (false, true): role = .cli
            case (false, false): role = .readOnly
            }
        }
        return BrewMDMDaemonStatusService(provider: provider)
    }
    server.activate()
    defer {
        listener.invalidate()
        withExtendedLifetime(server) {}
    }

    let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
    connection.remoteObjectInterface = NSXPCInterface(with: BrewMDMDaemonStatusXPCProtocol.self)
    defer { connection.invalidate() }

    let requestIdentifier = UUID()
    let outcome: StatusCall.Outcome = await withCheckedContinuation { continuation in
        let gate = SingleShotResumeGate()
        let finish: @Sendable (StatusCall.Outcome) -> Void = { result in
            if gate.claim() {
                continuation.resume(returning: result)
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { finish(.timedOut) }
        connection.interruptionHandler = { finish(.refused) }
        connection.invalidationHandler = { finish(.refused) }
        connection.activate()
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
            finish(.refused)
        }) as? BrewMDMDaemonStatusXPCProtocol else {
            finish(.unexpected)
            return
        }
        proxy.status(BrewMDMDaemonStatusXPCRequest(requestIdentifier: requestIdentifier)) { response in
            finish(response.requestIdentifier == requestIdentifier ? .reply : .unexpected)
        }
    }
    return StatusCall(outcome, provider.exportedRole.withLock { $0 }, calls: provider.calls.withLock { $0 })
}
