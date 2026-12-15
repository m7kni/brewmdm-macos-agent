import BrewMDMProtocol
import Foundation
import XCTest

@testable import BrewMDMMacOSProcess

final class HomebrewMirrorAdmissionGateTests: XCTestCase {
    fileprivate static let instanceID = "00112233-4455-6677-8899-aabbccddeeff"
    private static let deviceID = "10112233-4455-6778-899a-bbccddeeff00"
    private static let target = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/wget")
    private static let artefact = String(repeating: "a", count: 64)

    private static func assignment(revision: UInt64 = 42, instanceID: String = instanceID) throws -> Data {
        try HomebrewMirrorAssignmentProtocolV1.encodeAssignment(HomebrewMirrorAssignmentV1(
            schemaId: HomebrewMirrorAssignmentV1Schema.assignmentID,
            protocolVersion: HomebrewMirrorAssignmentLimitsV1.protocolVersion,
            instanceId: instanceID,
            assignmentId: "018f3f66-2bd9-7b70-8000-000000000101",
            assignmentRevision: revision,
            materialisationPlanId: "018f3f66-2bd9-7b70-8000-000000000201",
            materialisationPlanDigest: "uQgbRg2H75v55-0A0c8Rj9N4FhVAYQ2EqWPyZ0lQF7M",
            configuration: HomebrewMirrorConfigurationV1(
                schemaId: HomebrewMirrorConfigurationV1Constants.schemaId,
                protocolVersion: 1,
                apiBaseURL: "https://mirror.internal.example:8443/homebrew/api",
                artifactBaseURL: "https://10.20.30.40/homebrew/v2",
                packageKind: "formula",
                artifactDomainNoFallback: true,
                publicAPIFallback: "forbidden",
                publicEgress: "forbidden",
                sourceBuildFallback: "forbidden"
            )
        ))
    }

    private static let request = HomebrewMirrorAdmissionRequest(
        operationID: "018f3f66-2bd9-7b70-8000-000000000501",
        deliveryAttemptID: "018f3f66-2bd9-7b70-8000-000000000502",
        offerDigest: "Yq7eWLp1SAU4zy7d0PF7dwRjNRSc99V_9-V8OoPvl6o",
        operation: .install,
        target: target
    )

    private static func offer(
        assignmentRaw: Data,
        formulaName: String = "homebrew/core/wget",
        mirrorURL: String? = nil,
        bottleTag: String = "arm64_tahoe"
    ) throws -> Data {
        let assignment = try HomebrewMirrorAssignmentProtocolV1.decodeAssignment(assignmentRaw)
        return try HomebrewMirrorArtefactAdmissionProtocolV1.encode(HomebrewMirrorArtefactAdmissionV1(
            schemaId: HomebrewMirrorArtefactAdmissionV1Schema.admissionID,
            protocolVersion: 1,
            operationId: request.operationID,
            deliveryAttemptId: request.deliveryAttemptID,
            offerDigest: request.offerDigest,
            materialisationJobId: "018f3f66-2bd9-7b70-8000-000000000601",
            materialisationJobDigest: "E2Stb-2Wax_Bns6u3iRSNwatmKOUH0DAgE1pbFUEzrY",
            assignmentId: assignment.assignmentId,
            assignmentRevision: assignment.assignmentRevision,
            assignmentDigest: HomebrewMirrorAssignmentProtocolV1.assignmentDigest(assignmentRaw),
            materialisationPlanId: assignment.materialisationPlanId,
            materialisationPlanDigest: assignment.materialisationPlanDigest,
            formulaName: formulaName,
            bottleTag: bottleTag,
            artefactSha256: artefact,
            mirrorUrl: mirrorURL ?? "https://10.20.30.40/homebrew/v2/homebrew/core/wget/blobs/sha256:" + artefact
        ))
    }

    private func gate(
        _ transport: FakeMirrorTransport,
        _ store: MemoryMirrorStore,
        bottleTag: String? = "arm64_tahoe",
        instanceID: String = HomebrewMirrorAdmissionGateTests.instanceID,
        metadata: RecordingFormulaMetadataReader? = nil,
        clock: MirrorGrantFixtureClock = MirrorGrantFixtureClock(),
        pinned: PolicyPinnedTrustV2? = nil
    ) -> HomebrewMirrorAdmissionGate {
        let counter = EventCounter()
        return HomebrewMirrorAdmissionGate(
            transport: transport,
            store: store,
            formulaMetadata: metadata ?? RecordingFormulaMetadataReader(
                answer: Result { try HomebrewFormulaMetadataFixture.json(bottles: ["arm64_tahoe": Self.artefact]) }
            ),
            identity: { HomebrewMirrorEndpointIdentity(instanceID: instanceID, deviceID: Self.deviceID) },
            trustReader: { { try pinned ?? MirrorGrantFixture.pinned(instanceID: instanceID, deviceID: Self.deviceID) } },
            bottleTag: { bottleTag },
            now: { clock.now() },
            newEventID: { counter.next() }
        )
    }

    func testWithoutAMirrorAssignmentNothingChanges() async throws {
        let transport = FakeMirrorTransport(fetch: .success(.none))
        let store = MemoryMirrorStore()
        let decision = await gate(transport, store).admit(Self.request)
        XCTAssertEqual(decision, .noMirror)
        let calls = await transport.calls
        XCTAssertEqual(calls, ["fetch"])
        XCTAssertNil(store.record)
        let permitted = await gate(transport, store).localOperationPermitted(operation: .install, target: Self.target)
        XCTAssertTrue(permitted)
    }

    func testAdmittedOperationGetsTheMirrorEnvironmentAfterRetentionAndSelection() async throws {
        let raw = try Self.assignment()
        let offer = try Self.offer(assignmentRaw: raw)
        let transport = FakeMirrorTransport(fetch: .success(.assignment(raw)), offer: .success(.offer(offer)), signsOffer: true)
        let store = MemoryMirrorStore()
        let decision = await gate(transport, store).admit(Self.request)
        guard case .admitted(let admission) = decision else { return XCTFail("expected a verified grant") }
        let boundary = admission.boundary
        XCTAssertEqual(boundary.admissionEnvironment, [
            "HOMEBREW_API_DOMAIN": "https://mirror.internal.example:8443/homebrew/api",
            "HOMEBREW_ARTIFACT_DOMAIN": "https://10.20.30.40/homebrew/v2",
            "HOMEBREW_ARTIFACT_DOMAIN_NO_FALLBACK": "1",
        ])
        let calls = await transport.calls
        XCTAssertEqual(calls, ["fetch", "receipt", "effective", "offer", "admission"])
        // The admission body is the offer's exact bytes.
        let admissionBody = await transport.admissionBodies.first
        XCTAssertEqual(admissionBody, offer)
        let offerBody = try await transport.firstBody("offerBodies")
        let offerRequest = try HomebrewMirrorArtefactAdmissionProtocolV1.decodeOfferRequest(offerBody)
        XCTAssertEqual(offerRequest.bottleTag, "arm64_tahoe")
        XCTAssertEqual(offerRequest.operationId, Self.request.operationID)
        let receipt = try HomebrewMirrorAssignmentProtocolV1.decodeReceipt(try await transport.firstBody("receiptBodies"))
        XCTAssertEqual(receipt.deviceId, Self.deviceID)
        XCTAssertEqual(receipt.assignmentDigest, HomebrewMirrorAssignmentProtocolV1.assignmentDigest(raw))
        let selected = try HomebrewMirrorAssignmentProtocolV1.decodeEffectiveReport(try await transport.firstBody("effectiveBodies"))
        XCTAssertEqual(selected.effectiveState, .selected)
        let record = try XCTUnwrap(store.record)
        XCTAssertEqual(record.assignment, raw)
        XCTAssertEqual(record.highestRevisions, [Self.instanceID: 42])
        XCTAssertTrue(record.receiptDelivered && record.selectedDelivered)
        // A selected mirror blocks local and scheduled formula installs, which
        // have no operation tuple to admit, but not uninstalls or casks.
        let localInstall = await gate(transport, store).localOperationPermitted(operation: .install, target: Self.target)
        let localUpgrade = await gate(transport, store).localOperationPermitted(operation: .upgrade, target: Self.target)
        let localUninstall = await gate(transport, store).localOperationPermitted(operation: .uninstall, target: Self.target)
        let cask = await gate(transport, store).localOperationPermitted(
            operation: .install, target: HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/firefox")
        )
        XCTAssertFalse(localInstall)
        XCTAssertFalse(localUpgrade)
        XCTAssertTrue(localUninstall)
        XCTAssertTrue(cask)
    }

    func testSignedUpgradeCanOnlyAuthoriseTheSameOperation() async throws {
        let raw = try Self.assignment()
        let offer = try Self.offer(assignmentRaw: raw)
        let grant = try MirrorGrantFixture.signed(offerBytes: offer, instanceID: Self.instanceID, operation: .upgrade)
        let transport = FakeMirrorTransport(
            fetch: .success(.assignment(raw)), offer: .success(.offer(offer)), admission: .success(.grant(grant))
        )
        let request = HomebrewMirrorAdmissionRequest(
            operationID: Self.request.operationID, deliveryAttemptID: Self.request.deliveryAttemptID,
            offerDigest: Self.request.offerDigest, operation: .upgrade, target: Self.target
        )
        let gate = gate(transport, MemoryMirrorStore())
        guard case .admitted = await gate.admit(request) else { return XCTFail("expected the signed upgrade grant") }
        let wrongOperation = await gate.admit(Self.request)
        XCTAssertEqual(wrongOperation, .refused)
    }

    func testEverySignedCoordinateMustMatchTheOriginalOffer() async throws {
        let raw = try Self.assignment()
        let offer = try Self.offer(assignmentRaw: raw)
        let otherID = "018f3f66-2bd9-7b70-8000-000000000799"
        let otherDigest = "E2Stb-2Wax_Bns6u3iRSNwatmKOUH0DAgE1pbFUEzrY"
        let thirdDigest = "Yq7eWLp1SAU4zy7d0PF7dwRjNRSc99V_9-V8OoPvl6o"
        func rejects<Value>(_ key: WritableKeyPath<HomebrewMirrorArtefactAdmissionGrantV1, Value>, _ value: Value) async throws {
            let grant = try MirrorGrantFixture.signed(offerBytes: offer, instanceID: Self.instanceID) { $0[keyPath: key] = value }
            let pinned = try MirrorGrantFixture.pinned(instanceID: Self.instanceID)
            XCTAssertTrue(try HomebrewMirrorArtefactAdmissionGrantProtocolV1.verify(grant, pinned: pinned, nowUnixSeconds: MirrorGrantFixture.issuedAt))
            let transport = FakeMirrorTransport(
                fetch: .success(.assignment(raw)), offer: .success(.offer(offer)), admission: .success(.grant(grant))
            )
            let decision = await gate(transport, MemoryMirrorStore()).admit(Self.request)
            XCTAssertEqual(decision, .refused, "accepted a different coordinate: \(key)")
        }
        try await rejects(\.operationId, otherID)
        try await rejects(\.deliveryAttemptId, otherID)
        try await rejects(\.offerDigest, otherDigest)
        try await rejects(\.operation, "upgrade")
        try await rejects(\.materialisationJobId, otherID)
        try await rejects(\.materialisationJobDigest, thirdDigest)
        try await rejects(\.assignmentId, otherID)
        try await rejects(\.assignmentRevision, 43)
        try await rejects(\.assignmentDigest, otherDigest)
        try await rejects(\.materialisationPlanId, otherID)
        try await rejects(\.materialisationPlanDigest, otherDigest)
        try await rejects(\.formulaName, "homebrew/core/curl")
        try await rejects(\.bottleTag, "arm64_sequoia")
        try await rejects(\.artefactSha256, String(repeating: "b", count: 64))
        try await rejects(\.mirrorUrl, "https://10.20.30.40/homebrew/v2/homebrew/core/wget/other")
    }

    func testSignedGrantRequiresTheActiveRootAndEpoch() async throws {
        let raw = try Self.assignment()
        let offer = try Self.offer(assignmentRaw: raw)
        let roots = [
            try MirrorGrantFixture.pinned(instanceID: Self.instanceID, keyByte: 0x22),
            try MirrorGrantFixture.pinned(instanceID: Self.instanceID, epoch: 2),
        ]
        for pinned in roots {
            let transport = FakeMirrorTransport(fetch: .success(.assignment(raw)), offer: .success(.offer(offer)), signsOffer: true)
            let decision = await gate(transport, MemoryMirrorStore(), pinned: pinned).admit(Self.request)
            XCTAssertEqual(decision, .refused)
        }
    }

    func testObservedExpiryCannotBeUndoneByClockRollback() async throws {
        let raw = try Self.assignment()
        let offer = try Self.offer(assignmentRaw: raw)
        let transport = FakeMirrorTransport(fetch: .success(.assignment(raw)), offer: .success(.offer(offer)), signsOffer: true)
        let clock = MirrorGrantFixtureClock()
        let gate = gate(transport, MemoryMirrorStore(), clock: clock)
        guard case .admitted(let admission) = await gate.admit(Self.request) else { return XCTFail("expected a verified grant") }

        clock.set(MirrorGrantFixture.expiresAt)
        XCTAssertThrowsError(try admission.revalidate(for: Self.request)) {
            XCTAssertEqual($0 as? HomebrewMirrorLaunchRefusal, .refused)
        }
        clock.set(MirrorGrantFixture.issuedAt)
        let retried = await gate.admit(Self.request)
        XCTAssertEqual(retried, .refused)
    }

    func testRefusedOfferAndRefusedAdmissionFailTheOperation() async throws {
        let raw = try Self.assignment()
        let refusedOffer = FakeMirrorTransport(fetch: .success(.assignment(raw)), offer: .success(.refused))
        let first = await gate(refusedOffer, MemoryMirrorStore()).admit(Self.request)
        XCTAssertEqual(first, .refused)
        let firstCalls = await refusedOffer.calls
        XCTAssertFalse(firstCalls.contains("admission"))

        let refusedAdmission = FakeMirrorTransport(
            fetch: .success(.assignment(raw)), offer: .success(.offer(try Self.offer(assignmentRaw: raw))), admission: .success(.refused)
        )
        let second = await gate(refusedAdmission, MemoryMirrorStore()).admit(Self.request)
        XCTAssertEqual(second, .refused)
    }

    func testUnreachableOfferOrAdmissionIsUnavailable() async throws {
        let raw = try Self.assignment()
        let offerDown = FakeMirrorTransport(fetch: .success(.assignment(raw)), offer: .failure(FakeMirrorTransport.Down()))
        let first = await gate(offerDown, MemoryMirrorStore()).admit(Self.request)
        XCTAssertEqual(first, .unavailable)
        let admissionDown = FakeMirrorTransport(
            fetch: .success(.assignment(raw)), offer: .success(.offer(try Self.offer(assignmentRaw: raw))), admission: .failure(FakeMirrorTransport.Down())
        )
        let second = await gate(admissionDown, MemoryMirrorStore()).admit(Self.request)
        XCTAssertEqual(second, .unavailable)
        let garbled = FakeMirrorTransport(fetch: .success(.assignment(raw)), offer: .success(.offer(Data("{}".utf8))))
        let third = await gate(garbled, MemoryMirrorStore()).admit(Self.request)
        XCTAssertEqual(third, .unavailable)
    }

    func testAnOfferThatDoesNotMatchThisDeviceIsRefusedWithoutAdmission() async throws {
        let raw = try Self.assignment()
        let otherAssignment = try Self.assignment(revision: 43)
        for offer in [
            try Self.offer(assignmentRaw: otherAssignment),
            try Self.offer(assignmentRaw: raw, formulaName: "homebrew/core/curl"),
            try Self.offer(assignmentRaw: raw, mirrorURL: "https://elsewhere.example/homebrew/v2/blob"),
            try Self.offer(assignmentRaw: raw, mirrorURL: "https://10.20.30.40/homebrew/v2x/blob"),
            try Self.offer(assignmentRaw: raw, bottleTag: "x86_64_linux"),
        ] {
            let transport = FakeMirrorTransport(fetch: .success(.assignment(raw)), offer: .success(.offer(offer)), signsOffer: true)
            let decision = await gate(transport, MemoryMirrorStore()).admit(Self.request)
            XCTAssertEqual(decision, .refused)
            let calls = await transport.calls
            XCTAssertFalse(calls.contains("admission"))
        }
    }

    func testUndeliveredSelectionBlocksAdmissionAndRetriesTheSameBytes() async throws {
        let raw = try Self.assignment()
        let store = MemoryMirrorStore()
        let receiptDown = FakeMirrorTransport(fetch: .success(.assignment(raw)), receipt: .failure(FakeMirrorTransport.Down()))
        let first = await gate(receiptDown, store).admit(Self.request)
        XCTAssertEqual(first, .unavailable)
        let firstCalls = await receiptDown.calls
        XCTAssertFalse(firstCalls.contains("offer"))
        let firstReceipt = try await receiptDown.firstBody("receiptBodies")

        let recovered = FakeMirrorTransport(
            fetch: .success(.assignment(raw)), offer: .success(.offer(try Self.offer(assignmentRaw: raw))), signsOffer: true
        )
        let second = await gate(recovered, store).admit(Self.request)
        guard case .admitted = second else { return XCTFail("decision = \(second)") }
        let retried = await recovered.receiptBodies.first
        XCTAssertEqual(retried, firstReceipt)
    }

    func testAnUnreachableAssignmentRouteKeepsTheLastDurableState() async throws {
        let raw = try Self.assignment()
        let store = MemoryMirrorStore()
        let selecting = FakeMirrorTransport(fetch: .success(.assignment(raw)), offer: .success(.refused))
        _ = await gate(selecting, store).admit(Self.request)
        // A selected mirror is still enforced when the assignment route is down.
        let down = FakeMirrorTransport(fetch: .failure(FakeMirrorTransport.Down()), offer: .success(.offer(try Self.offer(assignmentRaw: raw))), signsOffer: true)
        let enforced = await gate(down, store).admit(Self.request)
        guard case .admitted = enforced else { return XCTFail("decision = \(enforced)") }
        let calls = await down.calls
        XCTAssertEqual(calls, ["fetch", "offer", "admission"])
        // With nothing retained the device cannot know whether a mirror
        // applies: only an explicit 204 means no mirror, so it fails closed.
        let fresh = FakeMirrorTransport(fetch: .failure(FakeMirrorTransport.Down()))
        let unknown = await gate(fresh, MemoryMirrorStore()).admit(Self.request)
        XCTAssertEqual(unknown, .unavailable)
        let freshCalls = await fresh.calls
        XCTAssertEqual(freshCalls, ["fetch"])
    }

    func testRevisionsOnlyAdvanceAndOtherInstancesAreRefused() async throws {
        let store = MemoryMirrorStore()
        let higher = try Self.assignment(revision: 43)
        _ = await gate(FakeMirrorTransport(fetch: .success(.assignment(higher)), offer: .success(.refused)), store).admit(Self.request)
        XCTAssertEqual(store.record?.highestRevisions[Self.instanceID], 43)
        let lower = FakeMirrorTransport(fetch: .success(.assignment(try Self.assignment(revision: 42))))
        let stale = await gate(lower, store).admit(Self.request)
        XCTAssertEqual(stale, .unavailable)
        XCTAssertEqual(store.record?.assignment, higher)
        let lowerCalls = await lower.calls
        XCTAssertFalse(lowerCalls.contains("offer"))

        let foreign = FakeMirrorTransport(fetch: .success(.assignment(try Self.assignment(instanceID: "99999999-9999-4999-8999-999999999999"))))
        let refused = await gate(foreign, MemoryMirrorStore()).admit(Self.request)
        XCTAssertEqual(refused, .unavailable)
    }

    func testTheRevisionWatermarkIsKeptPerInstance() async throws {
        let store = MemoryMirrorStore()
        let first = try Self.assignment(revision: 43)
        _ = await gate(FakeMirrorTransport(fetch: .success(.assignment(first)), offer: .success(.refused)), store).admit(Self.request)
        // Re-enrolled into another instance, whose revisions start low.
        let otherInstance = "99999999-9999-4999-8999-999999999999"
        let second = try Self.assignment(revision: 5, instanceID: otherInstance)
        let transport = FakeMirrorTransport(fetch: .success(.assignment(second)), offer: .success(.refused))
        let decision = await gate(transport, store, instanceID: otherInstance).admit(Self.request)
        XCTAssertEqual(decision, .refused)
        let calls = await transport.calls
        XCTAssertEqual(calls, ["fetch", "receipt", "effective", "offer"])
        XCTAssertEqual(store.record?.assignment, second)
        XCTAssertEqual(store.record?.highestRevisions, [Self.instanceID: 43, otherInstance: 5])
    }

    func testWithdrawnAssignmentIsClearedReportedAndStopsApplying() async throws {
        let raw = try Self.assignment()
        let store = MemoryMirrorStore()
        _ = await gate(FakeMirrorTransport(fetch: .success(.assignment(raw)), offer: .success(.refused)), store).admit(Self.request)
        let withdrawn = FakeMirrorTransport(fetch: .success(.none))
        let decision = await gate(withdrawn, store).admit(Self.request)
        XCTAssertEqual(decision, .noMirror)
        let cleared = try HomebrewMirrorAssignmentProtocolV1.decodeEffectiveReport(try await withdrawn.firstBody("effectiveBodies"))
        XCTAssertEqual(cleared.effectiveState, .cleared)
        XCTAssertNil(store.record?.assignment)
        XCTAssertEqual(store.record?.highestRevisions[Self.instanceID], 42)
        let permitted = await gate(withdrawn, store).localOperationPermitted(operation: .install, target: Self.target)
        XCTAssertTrue(permitted)
    }

    func testCasksUninstallsAndUnknownBottleTags() async throws {
        let raw = try Self.assignment()
        let transport = FakeMirrorTransport(fetch: .success(.assignment(raw)))
        let cask = HomebrewMirrorAdmissionRequest(
            operationID: Self.request.operationID, deliveryAttemptID: Self.request.deliveryAttemptID, offerDigest: Self.request.offerDigest,
            operation: .upgrade, target: HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/firefox")
        )
        let uninstall = HomebrewMirrorAdmissionRequest(
            operationID: Self.request.operationID, deliveryAttemptID: Self.request.deliveryAttemptID, offerDigest: Self.request.offerDigest,
            operation: .uninstall, target: Self.target
        )
        let caskDecision = await gate(transport, MemoryMirrorStore()).admit(cask)
        let uninstallDecision = await gate(transport, MemoryMirrorStore()).admit(uninstall)
        XCTAssertEqual(caskDecision, .noMirror)
        XCTAssertEqual(uninstallDecision, .noMirror)
        let calls = await transport.calls
        XCTAssertEqual(calls, [])
        let unknownTag = await gate(FakeMirrorTransport(fetch: .success(.assignment(raw))), MemoryMirrorStore(), bottleTag: nil).admit(Self.request)
        XCTAssertEqual(unknownTag, .unavailable)
    }

    func testUnreadableStoredStateFailsClosed() async throws {
        let store = MemoryMirrorStore()
        store.loadFails = true
        let decision = await gate(FakeMirrorTransport(fetch: .success(.none)), store).admit(Self.request)
        XCTAssertEqual(decision, .unavailable)
        let permitted = await gate(FakeMirrorTransport(fetch: .success(.none)), store).localOperationPermitted(operation: .install, target: Self.target)
        XCTAssertFalse(permitted)
    }

    func testBottleTagTable() {
        XCTAssertEqual(HomebrewBottleTag.tag(macOSMajorVersion: 26, arm64: true), "arm64_tahoe")
        XCTAssertEqual(HomebrewBottleTag.tag(macOSMajorVersion: 15, arm64: true), "arm64_sequoia")
        XCTAssertEqual(HomebrewBottleTag.tag(macOSMajorVersion: 14, arm64: false), "sonoma")
        // macOS 27 is the minimum supported host; Homebrew names it golden_gate.
        XCTAssertEqual(HomebrewBottleTag.tag(macOSMajorVersion: 27, arm64: true), "arm64_golden_gate")
        XCTAssertEqual(HomebrewBottleTag.tag(macOSMajorVersion: 27, arm64: false), "golden_gate")
        XCTAssertNil(HomebrewBottleTag.tag(macOSMajorVersion: 28, arm64: true))
    }

    #if canImport(Darwin)
    /// The production provider must name a tag on every host the agent
    /// supports, or every mirrored formula operation would be unavailable.
    func testProductionBottleTagCoversTheSupportedRuntime() throws {
        XCTAssertNoThrow(try MacOSHostSupport.validate(effectiveUserID: 501, architecture: "arm64", operatingSystemMajor: 27))
        XCTAssertThrowsError(try MacOSHostSupport.validate(effectiveUserID: 501, architecture: "arm64", operatingSystemMajor: 26))
        XCTAssertNotNil(HomebrewBottleTag.tag(macOSMajorVersion: 27, arm64: true))
        XCTAssertNotNil(HomebrewBottleTag.current())
    }
    #endif

    func testLocalGuardRefusesFormulaInstallsOnlyWhileAMirrorIsRetained() async throws {
        let empty = MemoryMirrorStore()
        let unguarded = HomebrewMirrorLocalGuard(store: empty)
        let emptyInstall = await unguarded.localOperationPermitted(operation: .install, target: Self.target)
        let emptyAdmit = await unguarded.admit(Self.request)
        XCTAssertTrue(emptyInstall)
        XCTAssertEqual(emptyAdmit, .noMirror)

        let retained = MemoryMirrorStore()
        try retained.save(HomebrewMirrorAssignmentRecord(highestRevisions: [Self.instanceID: 42], assignment: try Self.assignment()))
        let guarded = HomebrewMirrorLocalGuard(store: retained)
        let install = await guarded.localOperationPermitted(operation: .install, target: Self.target)
        let upgrade = await guarded.localOperationPermitted(operation: .upgrade, target: Self.target)
        let uninstall = await guarded.localOperationPermitted(operation: .uninstall, target: Self.target)
        let cask = await guarded.localOperationPermitted(
            operation: .install, target: HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/firefox")
        )
        let remote = await guarded.admit(Self.request)
        XCTAssertFalse(install)
        XCTAssertFalse(upgrade)
        XCTAssertTrue(uninstall)
        XCTAssertTrue(cask)
        XCTAssertEqual(remote, .unavailable)

        let unreadable = MemoryMirrorStore()
        unreadable.loadFails = true
        let failed = await HomebrewMirrorLocalGuard(store: unreadable).localOperationPermitted(operation: .install, target: Self.target)
        XCTAssertFalse(failed)
    }

    // MARK: Operation network boundary (owner decision P6)

    func testRemoteNetworkBoundaryConvergesANewAssignmentBeforeAnyBrewRun() async throws {
        let raw = try Self.assignment()
        let transport = FakeMirrorTransport(fetch: .success(.assignment(raw)))
        let store = MemoryMirrorStore()
        let boundary = await gate(transport, store).networkBoundary(converging: true)
        XCTAssertEqual(boundary, .mirror(try XCTUnwrap(HomebrewMirrorNetworkBoundary(assignment: raw))))
        XCTAssertEqual(store.record?.assignment, raw)
        let calls = await transport.calls
        XCTAssertEqual(calls, ["fetch", "receipt", "effective"])
    }

    func testLocalNetworkBoundaryReadsDurableStateOnly() async throws {
        let raw = try Self.assignment()
        let transport = FakeMirrorTransport(fetch: .success(.none))
        let store = MemoryMirrorStore()
        try store.save(HomebrewMirrorAssignmentRecord(highestRevisions: [Self.instanceID: 42], assignment: raw))
        let boundary = await gate(transport, store).networkBoundary(converging: false)
        XCTAssertEqual(boundary, .mirror(try XCTUnwrap(HomebrewMirrorNetworkBoundary(assignment: raw))))
        let calls = await transport.calls
        XCTAssertEqual(calls, [])
        let guarded = await HomebrewMirrorLocalGuard(store: store).networkBoundary(converging: true)
        XCTAssertEqual(guarded, boundary)
        let none = await NoHomebrewMirrorAdmission().networkBoundary(converging: true)
        XCTAssertEqual(none, .publicDefault)
    }

    func testUnreachableControlPlaneLeavesTheDurableStateInCharge() async throws {
        // Nothing stored and no answer: the device cannot know whether a
        // mirror applies, so no brew run may start (the state reads and
        // prediction would reach the public API), and admission refuses too.
        let empty = MemoryMirrorStore()
        let down = FakeMirrorTransport(fetch: .failure(FakeMirrorTransport.Down()))
        let unknown = await gate(down, empty).networkBoundary(converging: true)
        XCTAssertEqual(unknown, .unavailable)
        let decision = await gate(down, empty).admit(Self.request)
        XCTAssertEqual(decision, .unavailable)

        // A retained assignment keeps confining every brew run while the
        // control plane is unreachable.
        let raw = try Self.assignment()
        let retained = MemoryMirrorStore()
        try retained.save(HomebrewMirrorAssignmentRecord(highestRevisions: [Self.instanceID: 42], assignment: raw))
        let kept = await gate(down, retained).networkBoundary(converging: true)
        XCTAssertEqual(kept, .mirror(try XCTUnwrap(HomebrewMirrorNetworkBoundary(assignment: raw))))

        let unreadable = MemoryMirrorStore()
        unreadable.loadFails = true
        let failed = await gate(down, unreadable).networkBoundary(converging: true)
        XCTAssertEqual(failed, .unavailable)
    }

    func testOnlyAConfirmedNoAssignmentLeavesARemoteOperationPublic() async throws {
        let confirmed = await gate(FakeMirrorTransport(fetch: .success(.none)), MemoryMirrorStore())
            .networkBoundary(converging: true)
        XCTAssertEqual(confirmed, .publicDefault)

        // No identity: the assignment cannot be asked for. With nothing
        // retained no brew run may start; a retained assignment still confines.
        struct NoIdentity: Error {}
        let raw = try Self.assignment()
        let retained = MemoryMirrorStore()
        try retained.save(HomebrewMirrorAssignmentRecord(highestRevisions: [Self.instanceID: 42], assignment: raw))
        for (store, expected) in [
            (MemoryMirrorStore(), HomebrewNetworkBoundary.unavailable),
            (retained, .mirror(try XCTUnwrap(HomebrewMirrorNetworkBoundary(assignment: raw)))),
        ] {
            let transport = FakeMirrorTransport(fetch: .success(.none))
            let anonymous = HomebrewMirrorAdmissionGate(
                transport: transport,
                store: store,
                formulaMetadata: RecordingFormulaMetadataReader(answer: .failure(RecordingFormulaMetadataReader.Unanswered())),
                identity: { throw NoIdentity() },
                trustReader: { { throw NoIdentity() } }
            )
            let boundary = await anonymous.networkBoundary(converging: true)
            XCTAssertEqual(boundary, expected)
            let calls = await transport.calls
            XCTAssertEqual(calls, [])
        }

        // An assignment for another instance is refused, not treated as "none".
        let foreign = try Self.assignment(instanceID: "ffeeddcc-bbaa-9988-7766-554433221100")
        let refused = await gate(FakeMirrorTransport(fetch: .success(.assignment(foreign))), MemoryMirrorStore())
            .networkBoundary(converging: true)
        XCTAssertEqual(refused, .unavailable)
    }

    func testAdmittedBoundaryIsTheSelectedAssignment() async throws {
        let raw = try Self.assignment()
        let offer = try Self.offer(assignmentRaw: raw)
        let transport = FakeMirrorTransport(fetch: .success(.assignment(raw)), offer: .success(.offer(offer)), signsOffer: true)
        let metadata = try RecordingFormulaMetadataReader(bottles: ["arm64_tahoe": Self.artefact, "arm64_sequoia": Self.otherArtefact])
        let decision = await gate(transport, MemoryMirrorStore(), metadata: metadata).admit(Self.request)
        let boundary = try XCTUnwrap(HomebrewMirrorNetworkBoundary(assignment: raw))
        guard case .admitted(let admission) = decision else { return XCTFail("expected a verified grant") }
        XCTAssertEqual(admission.boundary, boundary)
        // Homebrew's metadata was read for the target, under the selected assignment only.
        let targets = await metadata.targets
        let boundaries = await metadata.boundaries
        XCTAssertEqual(targets, [Self.target])
        XCTAssertEqual(boundaries, [boundary])
    }

    // MARK: The offered object is the bottle Homebrew would pour

    private static let otherArtefact = String(repeating: "b", count: 64)

    func testOfferForAnObjectHomebrewWouldNotPourIsRefusedWithoutAdmission() async throws {
        let raw = try Self.assignment()
        for metadata in [
            // The mirror's metadata selects another bottle for this Mac.
            try HomebrewFormulaMetadataFixture.json(bottles: ["arm64_tahoe": Self.otherArtefact]),
            // An exact-tag bottle wins over the offered all-platform object.
            try HomebrewFormulaMetadataFixture.json(bottles: ["arm64_tahoe": Self.otherArtefact, "all": Self.artefact]),
            // Only an older release's bottle: the agent never guesses that fallback.
            try HomebrewFormulaMetadataFixture.json(bottles: ["arm64_sequoia": Self.artefact]),
            // No bottle at all: Homebrew would have nothing of the offered object to pour.
            try HomebrewFormulaMetadataFixture.json(bottles: [:]),
            // The identity resolves to another formula (a rename or an alias).
            try HomebrewFormulaMetadataFixture.json(name: "wget2", bottles: ["arm64_tahoe": Self.artefact]),
            try HomebrewFormulaMetadataFixture.json(tap: "example/tools", bottles: ["arm64_tahoe": Self.artefact]),
        ] {
            let transport = FakeMirrorTransport(
                fetch: .success(.assignment(raw)), offer: .success(.offer(try Self.offer(assignmentRaw: raw))), signsOffer: true
            )
            let reader = RecordingFormulaMetadataReader(answer: .success(metadata))
            let decision = await gate(transport, MemoryMirrorStore(), metadata: reader).admit(Self.request)
            XCTAssertEqual(decision, .refused)
            let calls = await transport.calls
            XCTAssertEqual(calls, ["fetch", "receipt", "effective", "offer"])
        }
    }

    func testUnreadableHomebrewMetadataIsUnavailableWithoutAdmission() async throws {
        let raw = try Self.assignment()
        let badSHA = try HomebrewFormulaMetadataFixture.json(bottles: ["arm64_tahoe": String(repeating: "A", count: 64)])
        func formula(_ data: Data) throws -> Any {
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return try XCTUnwrap((root["formulae"] as? [Any])?.first)
        }
        let twoFormulae = try JSONSerialization.data(withJSONObject: [
            "formulae": [
                try formula(HomebrewFormulaMetadataFixture.json(bottles: ["arm64_tahoe": Self.artefact])),
                try formula(HomebrewFormulaMetadataFixture.json(name: "curl", bottles: [:])),
            ],
            "casks": [Any](),
        ] as [String: Any])
        for answer: Result<Data, Error> in [
            .failure(RecordingFormulaMetadataReader.Unanswered()),
            .success(Data("Error: No available formula with the name \"homebrew/core/wget\".".utf8)),
            .success(Data("{}".utf8)),
            .success(badSHA),
            .success(twoFormulae),
        ] {
            let transport = FakeMirrorTransport(
                fetch: .success(.assignment(raw)), offer: .success(.offer(try Self.offer(assignmentRaw: raw))), signsOffer: true
            )
            let reader = RecordingFormulaMetadataReader(answer: answer)
            let decision = await gate(transport, MemoryMirrorStore(), metadata: reader).admit(Self.request)
            XCTAssertEqual(decision, .unavailable)
            let calls = await transport.calls
            XCTAssertFalse(calls.contains("admission"))
        }
    }

    func testTheAllPlatformBottleIsTheObjectWhenNoExactTagExists() async throws {
        let raw = try Self.assignment()
        let transport = FakeMirrorTransport(
            fetch: .success(.assignment(raw)), offer: .success(.offer(try Self.offer(assignmentRaw: raw))), signsOffer: true
        )
        let reader = try RecordingFormulaMetadataReader(bottles: ["all": Self.artefact, "x86_64_linux": Self.otherArtefact])
        let decision = await gate(transport, MemoryMirrorStore(), metadata: reader).admit(Self.request)
        guard case .admitted(let admission) = decision else { return XCTFail("expected a verified grant") }
        XCTAssertEqual(admission.boundary, try XCTUnwrap(HomebrewMirrorNetworkBoundary(assignment: raw)))
        let calls = await transport.calls
        XCTAssertEqual(calls.last, "admission")
    }
}

private final class EventCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> String {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return String(format: "018f3f66-2bd9-7b70-8000-%012d", value)
    }
}

private final class MemoryMirrorStore: HomebrewMirrorAssignmentPersisting, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: HomebrewMirrorAssignmentRecord?
    var loadFails = false
    var record: HomebrewMirrorAssignmentRecord? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
    struct Unreadable: Error {}
    func load() throws -> HomebrewMirrorAssignmentRecord? {
        lock.lock()
        defer { lock.unlock() }
        if loadFails { throw Unreadable() }
        return stored
    }
    func save(_ record: HomebrewMirrorAssignmentRecord) throws {
        lock.lock()
        defer { lock.unlock() }
        stored = record
    }
}

private actor FakeMirrorTransport: HomebrewMirrorAdmissionTransporting {
    struct Down: Error {}
    private let fetch: Result<HomebrewMirrorAssignmentFetch, Error>
    private let receipt: Result<Void, Error>
    private let effective: Result<Void, Error>
    private let offer: Result<HomebrewMirrorOfferAnswer, Error>
    private let admission: Result<HomebrewMirrorAdmissionAnswer, Error>
    private let signsOffer: Bool
    private(set) var calls: [String] = []
    private(set) var receiptBodies: [Data] = []
    private(set) var effectiveBodies: [Data] = []
    private(set) var offerBodies: [Data] = []
    private(set) var admissionBodies: [Data] = []

    init(
        fetch: Result<HomebrewMirrorAssignmentFetch, Error>,
        receipt: Result<Void, Error> = .success(()),
        effective: Result<Void, Error> = .success(()),
        offer: Result<HomebrewMirrorOfferAnswer, Error> = .failure(Down()),
        admission: Result<HomebrewMirrorAdmissionAnswer, Error> = .failure(Down()),
        signsOffer: Bool = false
    ) {
        self.fetch = fetch
        self.receipt = receipt
        self.effective = effective
        self.offer = offer
        self.admission = admission
        self.signsOffer = signsOffer
    }

    func firstBody(_ name: String) throws -> Data {
        let bodies = ["receiptBodies": receiptBodies, "effectiveBodies": effectiveBodies, "offerBodies": offerBodies, "admissionBodies": admissionBodies][name] ?? []
        guard let body = bodies.first else { throw Down() }
        return body
    }

    func fetchMirrorAssignment() async throws -> HomebrewMirrorAssignmentFetch {
        calls.append("fetch")
        return try fetch.get()
    }
    func sendMirrorAssignmentReceipt(_ body: Data) async throws {
        calls.append("receipt")
        receiptBodies.append(body)
        try receipt.get()
    }
    func sendMirrorEffectiveReport(_ body: Data) async throws {
        calls.append("effective")
        effectiveBodies.append(body)
        try effective.get()
    }
    func requestMirrorArtefactOffer(_ body: Data) async throws -> HomebrewMirrorOfferAnswer {
        calls.append("offer")
        offerBodies.append(body)
        return try offer.get()
    }
    func requestMirrorArtefactAdmission(_ body: Data) async throws -> HomebrewMirrorAdmissionAnswer {
        calls.append("admission")
        admissionBodies.append(body)
        if signsOffer {
            return .grant(try MirrorGrantFixture.signed(
                offerBytes: body, instanceID: HomebrewMirrorAdmissionGateTests.instanceID
            ))
        }
        return try admission.get()
    }
}
