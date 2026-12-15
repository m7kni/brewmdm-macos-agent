import BrewMDMProtocol
import CryptoKit
import Foundation
import Synchronization

@testable import BrewMDMMacOSProcess

/// Inert, deterministic test roots. No key or clock comes from the host.
enum MirrorGrantFixture {
    static let issuedAt: UInt64 = 1_800_000_000
    static let expiresAt = issuedAt + 30
    static let deviceID = "10112233-4455-6778-899a-bbccddeeff00"
    static let tag = "arm64_tahoe"
    static let sha = String(repeating: "a", count: 64)

    static func pinned(
        instanceID: String, deviceID: String = deviceID, epoch: UInt64 = 1, keyByte: UInt8 = 0x11
    ) throws -> PolicyPinnedTrustV2 {
        let key = try key(keyByte)
        let publicKey = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(key.publicKey.x963Representation)
        return try PolicyPinnedTrustV2(
            instanceId: instanceID, deviceId: deviceID, policyKeyEpoch: epoch,
            policyRootPublicKey: publicKey, policyRootFingerprint: EffectivePolicyProtocolV2.keyFingerprint(publicKey)
        )
    }

    static func signed(
        offerBytes: Data,
        instanceID: String,
        deviceID: String = deviceID,
        operation: HomebrewPolicyOperationV1 = .install,
        keyByte: UInt8 = 0x11,
        mutate: (inout HomebrewMirrorArtefactAdmissionGrantV1) -> Void = { _ in }
    ) throws -> HomebrewMirrorArtefactAdmissionGrantV1 {
        let offer = try HomebrewMirrorArtefactAdmissionProtocolV1.decodeAdmission(offerBytes)
        var value = HomebrewMirrorArtefactAdmissionGrantV1(
            schemaId: HomebrewMirrorArtefactAdmissionGrantV1Schema.grantID, protocolVersion: 1,
            grantId: "018f3f66-2bd9-7b70-8000-000000000701", instanceId: instanceID, deviceId: deviceID,
            operationId: offer.operationId, deliveryAttemptId: offer.deliveryAttemptId, offerDigest: offer.offerDigest,
            operation: operation.rawValue, materialisationJobId: offer.materialisationJobId,
            materialisationJobDigest: offer.materialisationJobDigest, assignmentId: offer.assignmentId,
            assignmentRevision: offer.assignmentRevision, assignmentDigest: offer.assignmentDigest,
            materialisationPlanId: offer.materialisationPlanId, materialisationPlanDigest: offer.materialisationPlanDigest,
            formulaName: offer.formulaName, bottleTag: offer.bottleTag, artefactSha256: offer.artefactSha256,
            mirrorUrl: offer.mirrorUrl, signingKeyEpoch: 1, issuedAt: issuedAt, expiresAt: expiresAt, signature: ""
        )
        mutate(&value)
        let message = try HomebrewMirrorArtefactAdmissionGrantProtocolV1.buildSignedBytes(value)
        let signature = try key(keyByte).signature(for: message).rawRepresentation
        value.signature = try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
            EffectivePolicyProtocolV2.encodeCanonicalBase64URL(signature)
        )
        return value
    }

    static func offer(
        assignment raw: Data, request: HomebrewMirrorAdmissionRequest, tag: String = tag
    ) throws -> Data {
        let assignment = try HomebrewMirrorAssignmentProtocolV1.decodeAssignment(raw)
        return try HomebrewMirrorArtefactAdmissionProtocolV1.encode(.init(
            schemaId: HomebrewMirrorArtefactAdmissionV1Schema.admissionID, protocolVersion: 1,
            operationId: request.operationID, deliveryAttemptId: request.deliveryAttemptID, offerDigest: request.offerDigest,
            materialisationJobId: "018f3f66-2bd9-7b70-8000-000000000601",
            materialisationJobDigest: "E2Stb-2Wax_Bns6u3iRSNwatmKOUH0DAgE1pbFUEzrY",
            assignmentId: assignment.assignmentId, assignmentRevision: assignment.assignmentRevision,
            assignmentDigest: HomebrewMirrorAssignmentProtocolV1.assignmentDigest(raw),
            materialisationPlanId: assignment.materialisationPlanId, materialisationPlanDigest: assignment.materialisationPlanDigest,
            formulaName: request.target.identity, bottleTag: tag, artefactSha256: sha,
            mirrorUrl: assignment.configuration.artifactBaseURL + "/" + request.target.identity + "/blobs/sha256:" + sha
        ))
    }

    static func verified(
        assignment raw: Data,
        request: HomebrewMirrorAdmissionRequest,
        store: any HomebrewMirrorAssignmentPersisting,
        clock: MirrorGrantFixtureClock = MirrorGrantFixtureClock()
    ) async throws -> HomebrewVerifiedMirrorAdmission {
        let assignment = try HomebrewMirrorAssignmentProtocolV1.decodeAssignment(raw)
        let transport = try FixtureMirrorGrantTransport(assignment: raw, request: request, instanceID: assignment.instanceId)
        let gate = try HomebrewMirrorAdmissionGate(
            transport: transport, store: store,
            formulaMetadata: RecordingFormulaMetadataReader(bottles: [tag: sha]),
            identity: { .init(instanceID: assignment.instanceId, deviceID: deviceID) },
            trustReader: { { try pinned(instanceID: assignment.instanceId) } },
            bottleTag: { tag }, now: { clock.now() }
        )
        guard case .admitted(let admission) = await gate.admit(request) else { throw FixtureMirrorGrantError.notAdmitted }
        return admission
    }

    private static func key(_ byte: UInt8) throws -> P256.Signing.PrivateKey {
        try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: byte, count: 32))
    }
}

private enum FixtureMirrorGrantError: Error { case notAdmitted }

private struct FixtureMirrorGrantTransport: HomebrewMirrorAdmissionTransporting {
    let assignment: Data
    let offer: Data
    let grant: HomebrewMirrorArtefactAdmissionGrantV1

    init(assignment: Data, request: HomebrewMirrorAdmissionRequest, instanceID: String) throws {
        self.assignment = assignment
        let offered = try MirrorGrantFixture.offer(assignment: assignment, request: request)
        offer = offered
        grant = try MirrorGrantFixture.signed(offerBytes: offered, instanceID: instanceID, operation: request.operation)
    }

    func fetchMirrorAssignment() async throws -> HomebrewMirrorAssignmentFetch { .assignment(assignment) }
    func sendMirrorAssignmentReceipt(_: Data) async throws {}
    func sendMirrorEffectiveReport(_: Data) async throws {}
    func requestMirrorArtefactOffer(_: Data) async throws -> HomebrewMirrorOfferAnswer { .offer(offer) }
    func requestMirrorArtefactAdmission(_ body: Data) async throws -> HomebrewMirrorAdmissionAnswer {
        body == offer ? .grant(grant) : .refused
    }
}

final class MirrorGrantFixtureStore: HomebrewMirrorAssignmentPersisting, Sendable {
    private let record = Mutex<HomebrewMirrorAssignmentRecord?>(nil)

    func load() -> HomebrewMirrorAssignmentRecord? { record.withLock { $0 } }
    func save(_ value: HomebrewMirrorAssignmentRecord) { record.withLock { $0 = value } }
}

final class MirrorGrantFixtureClock: Sendable {
    private let time = Mutex(MirrorGrantFixture.issuedAt)

    func now() -> Date { time.withLock { Date(timeIntervalSince1970: Double($0)) } }
    func set(_ value: UInt64) { time.withLock { $0 = value } }
}
