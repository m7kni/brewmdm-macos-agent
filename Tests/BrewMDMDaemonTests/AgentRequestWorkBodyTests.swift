import BrewMDMBuild
import BrewMDMDeviceIdentity
import BrewMDMEndpointLogStreaming
import BrewMDMInventoryCollector
import BrewMDMLogging
import BrewMDMManagedScript
import BrewMDMProtocol
import BrewMDMXPC
import CryptoKit
import Foundation
import Testing
@testable import BrewMDMDaemon
@testable import BrewMDMEnrollmentTransport
@testable import BrewMDMMacOSProcess
@testable import BrewMDMReportingTransport

/// Drives enrolment and the device session against scripted answers.
enum AgentRequestEnrolment {
    static let senders: [String: AgentRequestSender.Send] = [
        "claim-interactive": { sender, _ in
            _ = try await client(sender).begin(proposedDeviceName: "Test Mac", proposedPlacement: nil)
        },
        "claim-preauthorised": { sender, _ in try await enrol(sender) },
        "claim-proof": { sender, _ in try await enrol(sender) },
        "claim-challenge": { sender, _ in try await enrol(sender) },
        "claim-challenge-v1": { sender, _ in try await enrolInteractive(sender) },
        "claim-complete": { sender, _ in try await enrol(sender) },
        "claim-complete-v1": { sender, _ in try await enrolInteractive(sender) },
        "session-challenge": { sender, _ in try await acquireSession(sender) },
        "session": { sender, _ in try await acquireSession(sender) },
    ]

    private static let instance = "10000000-0000-4000-8000-000000000001"
    private static let claim = "20000000-0000-4000-8000-000000000001"
    private static let device = "30000000-0000-4000-8000-000000000001"
    private static let key = "40000000-0000-4000-8000-000000000001"
    private static let challenge = "50000000-0000-4000-8000-000000000001"
    private static let time: UInt64 = 1_800_000_000

    private static func client(_ sender: AgentRequestSender) throws -> InteractiveDeviceEnrollmentClient {
        InteractiveDeviceEnrollmentClient(
            origin: try EnrollmentOrigin(#require(URL(string: AgentRequestSender.origin))),
            signingKey: AgentRequestKey(),
            macIdentity: try #require(EnrollmentMacIdentity(
                serialNumber: "SYNTHETIC01", hardwareUUID: "60000000-0000-4000-8000-000000000001")),
            transport: sender.enrolment, platformPrefixValidator: AgentRequestPrefix(),
            unixSeconds: { time }, idempotencyKey: { AgentRequestSender.identifier }
        )
    }

    /// Claims with a token, proves the key and completes.
    private static func enrol(_ sender: AgentRequestSender) async throws {
        AgentRequestStub.answer("/agent/v1/enrollment/claims", status: 201) { request in
            let digest = try PreauthorisedEnrollmentProtocolV2.claimProofDigestV3(
                PreauthorisedEnrollmentProtocolV2.decodeClaimInitiationV3(request.body),
                coordinates: .init(authorizationUseId: challenge, claimId: claim, challengeId: challenge,
                                   deviceId: device, keyId: key))
            return [
                "messageType": "preauthorized-claim-created", "protocolVersion": 2, "instanceId": instance,
                "claimId": claim, "authorizationUseId": challenge, "claimSecret": AgentRequestSender.digest(2),
                "expiresAt": time + 300, "proofKind": "enrollment-key-possession",
                "challenge": AgentRequestSender.digest(3), "challengeId": challenge, "deviceId": device,
                "keyId": key, "method": "POST", "registeredRoute": "/agent/v1/enrollment/complete",
                "issuedAt": time, "challengeExpiresAt": time + 300, "bodyDigest": digest,
            ]
        }
        // The proof has no answer. The completion ends here: its answer makes no further request.
        AgentRequestStub.answer("/agent/v1/enrollment/complete") { _ in nil }
        AgentRequestStub.answer("/agent/v1/enrollment/challenges") { request in
            [
                "messageType": "enrollment-commitment-challenge", "protocolVersion": 2, "instanceId": instance,
                "deviceIdentityCustody": "system-keychain-root-helper/v1",
                "proofKind": "enrollment-commitment", "challenge": AgentRequestSender.digest(3),
                "challengeId": challenge, "deviceId": device, "keyId": key, "deviceAuthorityVersion": 3,
                "expectedPolicyKeyEpoch": 7, "platform": "macos", "homebrewPrefix": "/opt/homebrew",
                "method": "POST", "registeredRoute": "/agent/v1/enrollment/complete",
                "issuedAt": time, "expiresAt": time + 300, "bodyDigest": AgentRequestSender.digest(of: request.body),
            ]
        }
        let pending = try await client(sender).beginManaged(
            token: Data(repeating: 0, count: 32), proposedDeviceName: "Test Mac", proposedPlacement: nil)
        try await pending.provePreapproval()
        _ = try await pending.complete()
    }

    /// Claims interactively, proves the key and completes with the v1 commitment shape.
    private static func enrolInteractive(_ sender: AgentRequestSender) async throws {
        AgentRequestStub.answer("/agent/v1/enrollment/claims", status: 201) { request in
            [
                "messageType": "interactive-claim-created", "protocolVersion": 2, "instanceId": instance,
                "claimId": claim, "claimSecret": AgentRequestSender.digest(2), "locatorCode": "01HJKMNP",
                "verificationUri": "\(AgentRequestSender.origin)/activate-device?code=01HJKMNP",
                "expiresAt": time + 300, "proofKind": "enrollment-key-possession",
                "challenge": AgentRequestSender.digest(3), "challengeId": challenge, "deviceId": device,
                "keyId": key, "method": "POST", "registeredRoute": "/agent/v1/enrollment/complete",
                "issuedAt": time, "challengeExpiresAt": time + 300,
                "bodyDigest": AgentRequestSender.digest(of: request.body),
            ]
        }
        AgentRequestStub.answer("/agent/v1/enrollment/reader-selection") { _ in nil }
        AgentRequestStub.answer("/agent/v1/enrollment/complete") { _ in nil }
        AgentRequestStub.answer("/agent/v1/enrollment/challenges") { request in
            [
                "messageType": "enrollment-commitment-challenge", "protocolVersion": 1, "instanceId": instance,
                "proofKind": "enrollment-commitment", "challenge": AgentRequestSender.digest(3),
                "challengeId": challenge, "deviceId": device, "keyId": key, "deviceAuthorityVersion": 3,
                "expectedPolicyKeyEpoch": 7, "platform": "macos", "homebrewPrefix": "/opt/homebrew",
                "method": "POST", "registeredRoute": "/agent/v1/enrollment/complete",
                "issuedAt": time, "expiresAt": time + 300, "bodyDigest": AgentRequestSender.digest(of: request.body),
            ]
        }
        let pending = try await client(sender).begin(proposedDeviceName: "Test Mac", proposedPlacement: nil)
        try await pending.provePreapproval()
        _ = try await pending.complete()
    }

    private static func acquireSession(_ sender: AgentRequestSender) async throws {
        AgentRequestStub.answer("/agent/v1/authentication/challenges") { request in
            [
                "messageType": "proof-challenge", "protocolVersion": 2, "instanceId": instance,
                "proofKind": "device-session", "challenge": AgentRequestSender.digest(3), "challengeId": challenge,
                "deviceId": device, "keyId": key, "method": "POST", "registeredRoute": "/agent/v1/authentication/session",
                "issuedAt": time, "expiresAt": time + 60, "bodyDigest": AgentRequestSender.digest(of: request.body),
            ]
        }
        _ = try await DeviceSessionClient(
            instanceId: instance, deviceId: device, keyId: key,
            proofBuilder: DeviceIdentityProofBuilder(signingKey: AgentRequestKey()), transport: sender.agent,
            idempotencyKey: { AgentRequestSender.identifier }, now: { Date(timeIntervalSince1970: TimeInterval(time)) }
        ).acquireSession()
    }
}

/// Drives what the daemon asks for a signed-in user.
enum AgentRequestConsole {
    static let senders: [String: AgentRequestSender.Send] = [
        "catalogue-query": { sender, _ in _ = await submitter(sender).catalogue(for: user) },
        "catalogue-request": { sender, _ in
            _ = await submitter(sender).submitCatalogueRequest(.init(
                requestIdentifier: UUID(), packageKind: .formula, packageIdentity: "homebrew/core/ripgrep",
                justification: "Example", localUser: user))
        },
        "catalogue-self-install": { sender, _ in
            _ = await submitter(sender).submitSelfInstall(.init(
                requestIdentifier: UUID(), packageKind: .formula, packageIdentity: "homebrew/core/ripgrep",
                localUser: user))
        },
        "managed-items-query": { sender, _ in
            _ = await submitter(sender).managedCatalogue(try .init(search: nil, cursor: nil), for: user)
        },
        "managed-items-query-store-apps": { sender, _ in
            _ = await submitter(sender).managedCatalogue(
                try .init(search: nil, cursor: nil, version: .storeApps), for: user)
        },
        "managed-items-query-packages": { sender, _ in
            _ = await submitter(sender).managedCatalogue(
                try .init(search: nil, cursor: nil, version: .packages), for: user)
        },
        "managed-items-request": { sender, _ in
            _ = await submitter(sender).requestManagedPackage(
                try .init(itemID: item, offerID: offer, revisionID: revision, targetVersion: "1.0"),
                key: UUID(), for: user)
        },
        "managed-items-store-request": { sender, _ in
            _ = await submitter(sender).requestManagedStoreApp(
                try .init(itemID: item, offerID: offer, appStoreID: "1000000001"), key: UUID(), for: user)
        },
        "notices-query": { sender, _ in _ = try await notices(sender).notices(for: user) },
        "notices-receipt": { sender, _ in
            _ = try await notices(sender).reportNotice(item, event: .acknowledged, for: user)
        },
    ]

    private static let user = BrewMDMLocalMacOSUser(uid: 501, auditSessionID: 7)
    private static let item = "11111111-1111-4111-8111-111111111111"
    private static let offer = "22222222-2222-4222-8222-222222222222"
    private static let revision = "33333333-3333-4333-8333-333333333333"

    private static func submitter(_ sender: AgentRequestSender) -> BrewMDMDaemonSelfInstallSubmitter {
        BrewMDMDaemonSelfInstallSubmitter(requestContext: { (sender.agent, sender.session) })
    }

    private static func notices(_ sender: AgentRequestSender) -> BrewMDMDaemonCompanionNotices {
        BrewMDMDaemonCompanionNotices(requestContext: { (sender.agent, sender.session) })
    }
}

/// Drives the journals and gates behind scripts, Homebrew work and the log stream.
enum AgentRequestWork {
    static let senders: [String: AgentRequestSender.Send] = [
        "script-readiness": { sender, _ in
            _ = try await ScriptReadinessTransport(
                transport: sender.agent, resultIngressBytes: UInt64(ManagedScriptManifestLimits.pinned.admin.resultIngressBytes)
            ).inspectScriptReadiness(
                binding: ScriptReadinessBinding(
                    origin: AgentRequestSender.origin, instanceID: operationID, deviceID: deliveryID,
                    generation: "33333333-3333-4333-8333-333333333333"),
                credential: sender.session)
        },
        "script-result": { sender, _ in
            let limits = ManagedScriptManifestLimits.pinned
            let script = ManagedScript(
                identity: "10000000-0000-4000-8000-000000000001", revision: 7, purpose: .admin, interpreter: .zsh,
                executionContext: .coordinatorRoot, schedule: .once,
                runLimits: .init(timeoutMilliseconds: 1000, outputBytesPerStream: 128), body: "# Inert fixture")
            let run = ManagedScriptRun(
                binding: .init(
                    instanceId: "30000000-0000-4000-8000-000000000001",
                    deviceId: "30000000-0000-4000-8000-000000000002", effectiveRevision: 20,
                    runId: AgentRequestSender.identifier, startedAt: 1_800_000_001),
                result: .init(
                    script: script, outcome: .exited(status: 0),
                    standardOutput: .init(text: "fixture\n", truncated: false),
                    standardError: .init(text: "password=[MASKED]", truncated: true), durationMilliseconds: 25))
            try await sender.agent.submitScriptResult(
                ManagedScriptResultRecordV1.encode(run, limits: limits), origin: AgentRequestSender.origin,
                runID: AgentRequestSender.identifier, bodyLimit: limits.admin.resultIngressBytes,
                credential: sender.session)
        },
        "script-run": { sender, _ in
            let run = ScriptWorkRunV1(
                runId: AgentRequestSender.identifier, instanceId: "10000000-0000-4000-8000-000000000001",
                deviceKeySha256: AgentRequestSender.digest(0x20), issuedAt: 1_798_000_000_000,
                entryId: operationID, scriptId: operationID, revision: 3, purpose: "library", trigger: "assignment",
                runAs: ScriptWorkVocabularyV1.runAsRoot, startedAt: 1_798_000_001_000,
                finishedAt: 1_798_000_002_000, outcome: "exited", exitCode: 0, mayStillBeRunning: false,
                stdout: "London", stderr: "", stdoutTruncated: false, stderrTruncated: false)
            try await exchange(sender, file: "1800000001000.single.a.json", ScriptWorkProtocolV1.encodeRun(run))
        },
        "script-runner-status": { sender, _ in
            let status = ScriptWorkStatusV1(
                runnerVersion: "1.2.3", trustState: "ready", keyEpoch: 0,
                keyFingerprint: AgentRequestSender.digest(0x20), pinned: false, issuedAtFloor: 1_798_000_000_000,
                waiting: [.init(entryId: operationID, reason: ScriptWorkVocabularyV1.waitingReasonClockBehind)],
                droppedResults: 0, lastRefusal: "older-than-accepted")
            try await exchange(sender, file: "status.v1.json", ScriptWorkProtocolV1.encodeStatus(status))
        },
        "operation-acknowledgement": operation,
        "operation-start": operation,
        "operation-output-chunk": operation,
        "operation-result": operation,
        "operation-failure": { sender, _ in
            try await AgentRequestSender.withDirectory { directory in
                let committer = committer(sender, directory)
                let received = try committer.persistReceivedOffer(offer())
                try await committer.persistPrelaunchFailure(.init(
                    operationID: received.operationID, deliveryAttemptID: received.deliveryAttemptID,
                    canonicalOfferDigest: received.canonicalOfferDigest, failure: .policyChanged))
                try await committer.deliverPendingFailure()
            }
        },
        "command-output-chunk": { sender, _ in try await command(sender, exitStatus: 0) },
        "command-result": { sender, _ in try await command(sender, exitStatus: 0) },
        "command-failure": { sender, _ in try await command(sender, exitStatus: nil) },
        "endpoint-secret-receipt": { sender, _ in
            let context = try HomebrewEndpointSecretContext(
                delivery: JSONDecoder().decode(EndpointSecretDeliveryV1.self, from: Data("""
                {"schemaId":"urn:brewmdm:protocol:endpoint-secret-delivery:v1","protocolVersion":1,\
                "operationId":"\(operationID)","deliveryAttemptId":"\(deliveryID)",\
                "offerDigest":"\(AgentRequestSender.digest(0))","deliveryId":"\(AgentRequestSender.identifier)",\
                "bindings":[{"secretId":"44444444-4444-4444-8444-444444444444",\
                "revisionId":"55555555-5555-4555-8555-555555555555",\
                "environmentVariableName":"BREWMDM_TEST_MARKER","wrappedValue":"synthetic"}]}
                """.utf8)), acceptedAt: 1_700_000_000)
            _ = try await sender.agent.endpointSecretReceipt(
                JSONEncoder().encode(#require(context.receipt)), credential: sender.session)
        },
        "candidate-licence-evidence": { sender, _ in
            let package = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/example-formula")
            let evidence = try await HomebrewInstallCandidateLicenceEvidenceCollector(
                metadataRunner: AgentRequestBrew(), dependencyRunner: AgentRequestBrew(),
                now: { Date(timeIntervalSince1970: 1_786_485_600) },
                observationID: { UUID(uuidString: AgentRequestSender.identifier) ?? UUID() }
            ).collect(candidate: package, closure: [package])
            try await sender.agent.reportInstallCandidateLicenceEvidence(
                HomebrewInstallCandidateLicenceEvidenceCollector.encode(evidence),
                credential: sender.session)
        },
        "upgrade-safety-status": { sender, _ in
            let encoded = try UpgradeSafetyStatusWireEncoder.encode(.init(
                deferralID: AgentRequestSender.identifier, sequence: 0, previousStatusDigest: nil,
                binding: .init(
                    instanceID: instance, deviceID: device, operationID: operationID, deliveryAttemptID: deliveryID,
                    offerDigest: AgentRequestSender.digest(0),
                    policyIdentity: .init(
                        effectiveRevision: 7, authenticatedEnvelopeDigest: AgentRequestSender.digest(0)),
                    package: .init(kind: .cask, identity: "homebrew/cask/example"), targetVersion: "2.0",
                    upgradeRequirementID: "66666666-6666-4666-8666-666666666666", deadlineAt: nil),
                deadlineDisposition: .notReached, state: .evaluating, deferralCount: 0,
                observedBlockingProcesses: nil, observedAt: 1_787_820_000, nextEvaluationAt: nil,
                notificationGraceStartedAt: nil, operationStartReceiptAcceptedAt: nil))
            _ = try await sender.agent.reportUpgradeSafetyStatus(encoded.wireBytes, credential: sender.session)
        },
        "mirror-assignment-receipt": mirror,
        "mirror-assignment-report": mirror,
        "mirror-artefact-offer": mirror,
        "log-batch": { sender, _ in
            try await AgentRequestSender.withDirectory { directory in
                let outbox = try EndpointLogStreamOutbox(
                    location: directory.appending(path: "outbox"), signingKey: AgentRequestKey())
                try await outbox.apply(configuration: .init(
                    state: .enabled, issuedAt: 1, expiresAt: 1_000, retentionClass: .diagnostic), now: 10)
                try await outbox.recordLoss(.debug, count: 2, now: 10)
                try await outbox.record(
                    .init(component: .daemon, event: .daemonStarted, disposition: .available),
                    atUnixNanoseconds: 1_786_704_000_123_456_789, now: 10)
                let batch = try #require(try await outbox.pendingBatch(now: 10))
                _ = try await sender.agent.endpointLogBatch(body: batch.requestBytes, credential: sender.session)
            }
        },
    ]

    private static let operationID = "11111111-1111-4111-8111-111111111111"
    private static let deliveryID = "22222222-2222-4222-8222-222222222222"
    private static let instance = "00112233-4455-6677-8899-aabbccddeeff"
    private static let device = "10112233-4455-6778-899a-bbccddeeff00"

    /// Puts one file where the script runner leaves its answers, and lets the courier carry it.
    private static func exchange(_ sender: AgentRequestSender, file: String, _ bytes: Data) async throws {
        try await AgentRequestSender.withDirectory { directory in
            let results = directory.appending(path: "results")
            try FileManager.default.createDirectory(at: results, withIntermediateDirectories: false)
            try bytes.write(to: results.appending(path: file))
            _ = await ScriptWorkCourier(
                sessionAcquirer: sender.sessions, transport: sender.agent, enrollment: "synthetic",
                directory: directory.path, resultsDirectory: results.path, resultsOwner: getuid()
            ).exchange()
        }
    }

    private static let binding = TargetBindingV1(
        endpointId: "30000000-0000-4000-8000-000000000001", deviceKeyId: "40000000-0000-4000-8000-000000000001",
        deviceKeyFingerprint: AgentRequestSender.digest(0x20), authorityVersion: 1)
    private static let policy = PolicyIdentityV1(
        effectiveRevision: 1, authenticatedEnvelopeDigest: AgentRequestSender.digest(0x30))
    private static let target = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/wget")

    private static func offer() throws -> OperationOfferV1 {
        try buildOperationOfferV1(OperationOfferDraftV1(
            operationId: operationID, deliveryAttemptId: deliveryID, requestDigest: AgentRequestSender.digest(0x10),
            targetBinding: binding, operation: .install, target: target, policyIdentity: policy,
            offeredAt: 1_700_000_000, leaseExpiresAt: 1_700_000_100))
    }

    private static func client(_ sender: AgentRequestSender) -> HomebrewRemoteOperationClient {
        let agent = sender.agent, session = sender.session
        return HomebrewRemoteOperationClient(
            ports: .init(
                receiveOffer: { nil },
                acknowledge: { try await agent.acknowledgeOperation(body: $0, credential: session) },
                start: { try await agent.startOperation(body: $0, credential: session) },
                outputChunk: { try await agent.sendOperationOutputChunk(body: $0, credential: session) },
                commandOutputChunk: { try await agent.sendCommandOutputChunk(body: $0, credential: session) },
                result: { try await agent.sendOperationResult(body: $0, credential: session) },
                commandResult: { try await agent.sendCommandResult(body: $0, credential: session) },
                failure: { try await agent.sendOperationFailure(body: $0, credential: session) },
                commandFailure: { try await agent.sendCommandFailure(body: $0, credential: session) }
            ),
            now: { 1_700_000_012 }, wait: { _ in })
    }

    private static func committer(
        _ sender: AgentRequestSender, _ directory: URL
    ) -> HomebrewRemoteOperationJournalCommitter {
        HomebrewRemoteOperationJournalCommitter(
            journal: DarwinHomebrewRemoteOperationJournal(testDirectory: directory.path),
            client: client(sender), now: { 1_700_000_012 })
    }

    /// Answers each step with the server's receipt for it: the request's own coordinates and `adding`.
    private static func receipt(
        _ request: AgentRequestStub.Request, _ schema: String, keeping: [String] = [], adding: [String: Any] = [:]
    ) throws -> [String: Any] {
        let sent = try #require(try JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        let kept = Set(keeping + ["protocolVersion", "operationId", "deliveryAttemptId", "offerDigest"])
        var answer = sent.filter { kept.contains($0.key) }
        answer["schemaId"] = schema
        answer["acceptedAt"] = 1_700_000_013
        return answer.merging(adding) { _, new in new }
    }

    /// Runs one install through the journal: accepted, started, output delivered and result sent.
    private static let operation: AgentRequestSender.Send = { sender, _ in
        let path = "/agent/v1/operations/\(operationID)/"
        AgentRequestStub.answer(path + "acknowledgements") {
            try receipt($0, OperationSchemaIDsV1.operation_acknowledgement_receipt, keeping: ["journalDigest"],
                        adding: ["state": "acknowledged"])
        }
        AgentRequestStub.answer(path + "starts") {
            try receipt($0, OperationSchemaIDsV1.operation_start_receipt, keeping: ["policyIdentity"],
                        adding: ["state": "running"])
        }
        AgentRequestStub.answer(path + "output-chunks") {
            try receipt($0, OperationSchemaIDsV1.operation_output_chunk_receipt, keeping: ["ordinal", "payloadDigest"])
        }
        try await AgentRequestSender.withDirectory { directory in
            let committer = committer(sender, directory)
            let received = try committer.persistReceivedOffer(offer())
            let context = try HomebrewContainmentRemoteRecoveryContext(
                plan: HomebrewDependencyPlanV2(operation: .install, target: target, references: [target]),
                preState: HomebrewAuthoritativePackageState(entries: []))
            try await committer.acceptStart(.init(
                operationID: received.operationID, deliveryAttemptID: received.deliveryAttemptID,
                canonicalOfferDigest: received.canonicalOfferDigest, operation: .install, target: target,
                policyIdentity: received.policyIdentity, preStateDigest: context.preStateDigest,
                recoveryContext: context))
            try await committer.beginOutputCapture()
            let report = HomebrewContainmentReportV1(
                executionId: operationID, operation: .install, target: target,
                effectiveRevision: policy.effectiveRevision,
                authenticatedEnvelopeDigest: policy.authenticatedEnvelopeDigest,
                planDigest: AgentRequestSender.digest(0x40),
                preStateDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(context.preStateDigest),
                postStateDigest: AgentRequestSender.digest(0x60), outcome: .executedContained, unexpectedChanges: [])
            let digest = try canonicalHomebrewContainmentReportDigest(report)
            try await committer.persistTerminalDecision(.report(report, canonicalDigest: digest))
            try await committer.persistOutputCapture(.init(
                summary: .init(
                    stdoutCategories: ["progress-install"], stderrCategories: [], termination: "succeeded"),
                truncated: false, succeeded: true))
            try await committer.deliverPendingOutput()
            try await committer.persistReportDelivery(report: report, canonicalDigest: digest)
            try await committer.deliverPendingResult()
        }
    }

    /// Runs one read-only command through its journal. Without an exit status it is a failure.
    private static func command(_ sender: AgentRequestSender, exitStatus: UInt64?) async throws {
        AgentRequestStub.answer("/api/v1/agent/commands") {
            try receipt($0, OperationSchemaIDsV1.operation_output_chunk_receipt, keeping: ["ordinal", "payloadDigest"])
        }
        let offer = try buildCommandOfferV1(CommandOfferDraftV1(
            operationId: operationID, deliveryAttemptId: deliveryID, requestDigest: AgentRequestSender.digest(0x10),
            targetBinding: binding, subcommand: "doctor", mutating: false, target: nil, flags: [],
            policyIdentity: policy, offeredAt: 1_700_000_000, leaseExpiresAt: 1_700_000_100))
        try await AgentRequestSender.withDirectory { directory in
            _ = await HomebrewReadOnlyCommandWorker(
                journal: DarwinHomebrewReadOnlyCommandJournal(testDirectory: directory.path), client: client(sender),
                executor: AgentRequestCommand(exitStatus: exitStatus), now: { 1_700_000_012 }
            ).run(offer)
        }
    }

    /// Selects a mirror for one install and asks for its artefact.
    private static let mirror: AgentRequestSender.Send = { sender, _ in
        AgentRequestStub.answer("/agent/v1/homebrew-mirror-assignment/receipts") { _ in nil }
        AgentRequestStub.answer("/agent/v1/homebrew-mirror-assignment/effective") { _ in nil }
        let assignment = try HomebrewMirrorAssignmentProtocolV1.encodeAssignment(.init(
            schemaId: HomebrewMirrorAssignmentV1Schema.assignmentID,
            protocolVersion: HomebrewMirrorAssignmentLimitsV1.protocolVersion, instanceId: instance,
            assignmentId: "018f3f66-2bd9-7b70-8000-000000000101", assignmentRevision: 42,
            materialisationPlanId: "018f3f66-2bd9-7b70-8000-000000000201",
            materialisationPlanDigest: AgentRequestSender.digest(1),
            configuration: .init(
                schemaId: HomebrewMirrorConfigurationV1Constants.schemaId, protocolVersion: 1,
                apiBaseURL: "https://mirror.internal.example:8443/homebrew/api",
                artifactBaseURL: "https://mirror.internal.example/homebrew/v2", packageKind: "formula",
                artifactDomainNoFallback: true, publicAPIFallback: "forbidden", publicEgress: "forbidden",
                sourceBuildFallback: "forbidden")))
        let transport = AgentRequestMirror(sender: sender, assignment: assignment)
        try await AgentRequestSender.withDirectory { directory in
            _ = await HomebrewMirrorAdmissionGate(
                transport: transport, store: DarwinHomebrewMirrorAssignmentStore(directory: directory.path),
                formulaMetadata: transport, identity: { .init(instanceID: instance, deviceID: device) },
                trustReader: { { throw AgentHTTPTransportError.invalidResponse } }, bottleTag: { "arm64_tahoe" },
                now: { Date(timeIntervalSince1970: 1_786_485_600) },
                newEventID: { "018f3f66-2bd9-7b70-8000-000000000301" }
            ).admit(.init(
                operationID: "018f3f66-2bd9-7b70-8000-000000000501",
                deliveryAttemptID: "018f3f66-2bd9-7b70-8000-000000000502",
                offerDigest: AgentRequestSender.digest(3), operation: .install, target: target))
        }
    }
}

/// The P-256 key whose secret is one, so its public key is the same in every run.
struct AgentRequestKey: DeviceIdentitySigningKey {
    static let publicKey =
        "BGsX0fLhLEJH-Lzm5WOkQPJ3A32BLeszoPShOUXYmMKWT-NC4v4af5uO5-tKfA-eFivOM1drMV7Oy7ZAaDe_UfU"
    static var fingerprint: Data { Data(SHA256.hash(data: point)) }
    private static var point: Data {
        (try? DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(publicKey, expectedByteCount: 65)) ?? Data()
    }

    let backing = DeviceIdentityKeyBacking.systemKeychainRootHelper
    func publicKeyX963() async throws -> Data { Self.point }
    func sign(_ bytes: Data, purpose _: DeviceIdentitySigningPurpose) async throws -> Data {
        try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 0, count: 31) + [1])
            .signature(for: bytes).rawRepresentation
    }
}

private struct AgentRequestPrefix: EnrollmentPlatformPrefixValidationProviding {
    func beginValidation() throws -> EnrollmentPlatformPrefixValidation {
        let binding = try EnrollmentPlatformPrefixBinding.currentMacOSAuthority()
        return .init(binding: binding, canonicalProposal: try binding.canonicalProposalData(), recheck: {})
    }
}

private struct AgentRequestCommand: HomebrewReadOnlyCommandExecuting {
    let exitStatus: UInt64?

    func executeCapturing(_: HomebrewReadOnlyCommand) async -> HomebrewReadOnlyCommandExecution {
        .init(
            capture: .init(
                summary: .init(stdoutCategories: ["unrecognised"], stderrCategories: [], termination: "succeeded"),
                truncated: false, succeeded: true),
            exitStatus: exitStatus)
    }
}

private struct AgentRequestBrew: HomebrewCommandRunning, HomebrewDependencyCommandRunning {
    func run(_: HomebrewCommand) async throws -> HomebrewCommandOutput {
        HomebrewCommandOutput(stdout: Data("""
        {"formulae":[{"name":"example-formula","tap":"homebrew/core","full_name":"homebrew/core/example-formula",\
        "desc":null,"homepage":null,"versions":{"stable":"1"},"installed":[],"linked_keg":null,"keg_only":false,\
        "pinned":false,"outdated":false,"license":"MIT"}],"casks":[]}
        """.utf8))
    }

    func dependencies(for _: String, observation _: HomebrewDependencyObservation) async throws -> HomebrewCommandOutput {
        HomebrewCommandOutput(stdout: Data())
    }

    func dependencies(
        forEach _: [String], observation _: HomebrewDependencyObservation
    ) async throws -> HomebrewCommandOutput {
        HomebrewCommandOutput(stdout: Data("example-formula: \n".utf8))
    }
}

/// Serves one assignment and refuses every artefact, so nothing after the offer request is needed.
private struct AgentRequestMirror: HomebrewMirrorAdmissionTransporting, HomebrewMirrorFormulaMetadataReading {
    let sender: AgentRequestSender
    let assignment: Data

    func fetchMirrorAssignment() async throws -> HomebrewMirrorAssignmentFetch { .assignment(assignment) }
    func sendMirrorAssignmentReceipt(_ body: Data) async throws {
        try await sender.agent.mirrorAssignmentEvent(body, receipt: true, credential: sender.session)
    }
    func sendMirrorEffectiveReport(_ body: Data) async throws {
        try await sender.agent.mirrorAssignmentEvent(body, receipt: false, credential: sender.session)
    }
    func requestMirrorArtefactOffer(_ body: Data) async throws -> HomebrewMirrorOfferAnswer {
        _ = try await sender.agent.mirrorArtefactOffer(body, credential: sender.session)
        return .refused
    }
    func requestMirrorArtefactAdmission(_: Data) async throws -> HomebrewMirrorAdmissionAnswer { .refused }
    func formulaMetadata(
        for _: HomebrewPackageReferenceV1, under _: HomebrewMirrorNetworkBoundary
    ) async throws -> Data { Data() }
}
