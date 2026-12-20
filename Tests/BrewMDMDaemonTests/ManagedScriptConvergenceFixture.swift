import BrewMDMDeviceIdentity
import BrewMDMMacOSProcess
import BrewMDMPolicy
import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Synchronization
@testable import BrewMDMDaemon

/// Exercise the real accepted-head transaction, moving the session just before
/// the second transaction rather than racing a timer against the process.
struct ScriptConvergenceFixture: ScriptAdmissionProviding {
    let store: DarwinAtomicPolicyTrustStore
    let binding: BrewMDMEnrollmentBinding
    let response: Data
    let gate: DarwinHomebrewContainmentInvocationGate
    let beforeHead: @Sendable () async throws -> Void

    init(directory: String, binding: BrewMDMEnrollmentBinding,
         beforeHead: @escaping @Sendable () async throws -> Void = {}) async throws {
        self.binding = binding
        self.beforeHead = beforeHead
        gate = DarwinHomebrewContainmentInvocationGate(
            testDirectory: directory, expectedOwnerID: geteuid(), expectedGroupID: getegid()
        )
        store = DarwinAtomicPolicyTrustStore(
            testDirectory: directory, expectedOwnerID: geteuid(), expectedGroupID: getegid()
        )
        let key = P256.Signing.PrivateKey()
        let publicKey = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(key.publicKey.x963Representation)
        let trust = PolicyPinnedTrustV2(
            instanceId: binding.instanceID, deviceId: binding.deviceID, policyKeyEpoch: 1,
            policyRootPublicKey: publicKey, policyRootFingerprint: try EffectivePolicyProtocolV2.keyFingerprint(publicKey)
        )
        let initial = try VerifiedPolicyStateCodec.makeTrustOnly(pinnedTrust: trust)
        try await store.transaction { _ in .replace(initial, ()) }
        let issued = Self.now()
        let raw = """
        {"schemaId":"urn:brewmdm:protocol:effective-policy:v11","protocolVersion":11,
         "instanceId":"\(binding.instanceID)","deviceId":"\(binding.deviceID)",
         "baselineRevision":11,"effectiveRevision":14,"signingKeyEpoch":1,"issuedAt":\(issued),
         "canonicalPayloadSha256":"","canonicalPayloadLength":0,"signatures":[],
         "payload":{"schemaRevision":"brewmdm.effective-policy/v11",
           "formulae":{"admission":"open","allowed":[],"required":[],"prohibited":[]},
           "casks":{"admission":"open","allowed":[],"required":[],"prohibited":[]},
           "managedScripts":[{"scriptId":"10000000-0000-4000-8000-000000000001",
            "sourceId":"10000000-0000-4000-8000-000000000001","scriptRevision":7,"purpose":"admin",
            "interpreter":"zsh","executionContext":"daemon-non-root","body":"exit 0","schedule":{"kind":"once"},
            "runLimits":{"timeoutMilliseconds":1000,"outputBytesPerStream":128},
            "trigger":"assignment","expiresAt":\(issued + 3600)}]}}
        """
        var value = try JSONDecoder().decode(EffectivePolicyEnvelopeV11.self, from: Data(raw.utf8))
        let payload = try EffectivePolicyProtocolV11.canonicalPayload(value.payload)
        value.canonicalPayloadLength = UInt64(payload.count)
        value.canonicalPayloadSha256 = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: payload)))
        let input = try EffectivePolicyProtocolV11.signingInput(value, capabilities: ScriptAuthorityV3.readerSet)
        let signature = try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
            EffectivePolicyProtocolV2.encodeCanonicalBase64URL(key.signature(for: input).rawRepresentation)
        )
        value.signatures = [EffectivePolicySignatureV2(epoch: 1, signature: signature)]
        response = try EffectivePolicyProtocolV11.encode(value, capabilities: ScriptAuthorityV3.readerSet)
    }

    static func now() -> UInt64 { UInt64(Date().timeIntervalSince1970) }

    func enforcementContext() async throws -> PolicyEnforcementContext {
        try await PolicyTrustManager(store: store).enforcementContext(authority: binding.policyBootstrapAuthority())
    }

    func withAcceptedHead<Result: Sendable>(
        _ decide: @Sendable (PolicyEnforcementContext) throws -> Result
    ) async throws -> Result {
        try await beforeHead()
        return try await PolicyTrustManager(store: store).withEnforcementContext(
            authority: binding.policyBootstrapAuthority(), decide
        )
    }

    func cycle(custodian: BrewMDMEnrollmentCustodian, disk: DarwinBrewMDMEnrollmentBindingStore,
               keys: any DeviceIdentityKeyProvider) -> ManagedScriptDaemonCycle {
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: self, predictor: MacOSHomebrewDependencyPlanPredictor(),
            stateCollector: HomebrewInventoryAuthoritativeStateCollector(collectContent: { throw CancellationError() }),
            executor: MacOSHomebrewFixedOperationExecutor(),
            reportSink: HomebrewContainmentReportSink { _ in throw CancellationError() },
            mirrorAdmission: NoHomebrewMirrorAdmission()
        )
        return ManagedScriptDaemonCycle(custodian: custodian, bindingStore: disk, keyProvider: keys,
                                        gate: gate, coordinator: coordinator, now: Self.now)
    }
}

/// An eligible server loses the first result receipt. No requests leave URLSession.
final class ScriptConvergenceHTTP: URLProtocol {
    struct Exchange: Sendable {
        let policy: Data
        let publication: String
        var results: [Data] = []
        var paths: [String] = []
    }

    static let exchange = Mutex<Exchange?>(nil)
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        do {
            guard let url = request.url, request.value(forHTTPHeaderField: "Authorization") != nil,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"])
            else { throw URLError(.badServerResponse) }
            let body = scriptRequestBody(request)
            let reply = try Self.exchange.withLock { state -> Data in
                guard let current = state else { throw URLError(.badServerResponse) }
                state?.paths.append(url.path)
                if request.httpMethod == "GET", url.path == "/agent/v1/policy/effective" { return current.policy }
                guard request.httpMethod == "POST", url.path == "/agent/v1/scripts/results" else {
                    throw URLError(.badServerResponse)
                }
                if var fields = (try? JSONDecoder().decode([String: [String: String]].self, from: body))?["scriptReadiness"] {
                    guard fields.removeValue(forKey: "operation") == "inspect" else { throw URLError(.badServerResponse) }
                    fields["state"] = "eligible"
                    fields["inspectionId"] = "50000000-0000-4000-8000-000000000001"
                    fields["publicationId"] = current.publication
                    return try JSONEncoder().encode(["scriptReadiness": fields])
                }
                let result = try decodeManagedScriptResultV1(body)
                state?.results.append(body)
                if current.results.isEmpty { throw URLError(.resourceUnavailable) }
                return Data("""
                    {"status":"replayed","receipt":{"runId":"\(result.runId)","acceptedAt":"2026-09-06T12:00:00Z"}}
                    """.utf8)
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}
