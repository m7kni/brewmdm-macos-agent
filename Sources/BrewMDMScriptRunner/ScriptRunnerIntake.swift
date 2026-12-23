import BrewMDMProtocol
import CryptoKit
import Foundation

/// What one look at the work file found.
struct ScriptRunnerIntake: Sendable {
    var trustState: String
    var lastRefusal: String?
    var history: ScriptRunnerHistory?
    /// Signed by the trusted server, for this Mac, and not older than anything accepted before.
    var payload: ScriptWorkPayloadV1?
    var clockIsBehind = false

    static func refused(state: String, refusal: String?) -> Self {
        Self(trustState: state, lastRefusal: refusal)
    }
}

/// Reads and checks signed work. It starts nothing. The file belongs to the service account, so
/// its contents count only as far as the server's signature covers them.
struct ScriptRunnerIntakeReader: Sendable {
    private typealias Vocabulary = ScriptWorkVocabularyV1

    let configuration: ScriptRunnerConfiguration
    let state: ScriptRunnerState

    func read() async throws -> ScriptRunnerIntake {
        let root: PolicyRootV1
        switch try await ScriptRunnerTrust(configuration: configuration, state: state).current() {
        case .refused(let trustState, let refusal): return .refused(state: trustState, refusal: refusal)
        case .trusted(let trusted): root = trusted
        }

        var history: ScriptRunnerHistory
        switch state.load(ScriptRunnerPaths.history, as: ScriptRunnerHistory.self, version: ScriptRunnerHistory.currentVersion) {
        case .unknownVersion:
            return .refused(state: Vocabulary.trustStateReady, refusal: Vocabulary.refusalStateVersionUnknown)
        case .value(let stored) where stored.instanceId == root.instanceId:
            history = stored
        case .value, .absent, .unreadable:
            history = ScriptRunnerHistory(
                instanceId: root.instanceId, nowMilliseconds: configuration.nowMilliseconds()
            )
            try state.save(history, as: ScriptRunnerPaths.history)
        }

        var intake = ScriptRunnerIntake(trustState: Vocabulary.trustStateReady, history: history)
        guard let key = try? await configuration.devicePublicKey(),
              let device = try? ScriptWorkProtocolV1.deviceKeySHA256(
                  publicKey: DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(key)
              )
        else {
            intake.trustState = Vocabulary.trustStateIdentityUnavailable
            return intake
        }

        let document: Data
        do {
            guard let data = try ScriptRunnerFile.read(
                path: configuration.workFile, maximumBytes: Int(ScriptWorkLimitsV1.envelopeBytes),
                owner: configuration.serviceAccount.userID
            ) else { return intake }
            document = data
        } catch {
            intake.lastRefusal = Vocabulary.refusalFileUnsafe
            return intake
        }

        let now = configuration.nowMilliseconds()
        intake.clockIsBehind = history.clockIsBehind(nowMilliseconds: now)
        do {
            let payload = try ScriptWorkProtocolV1.authenticate(
                document,
                trust: ScriptWorkTrustV1(
                    instanceId: root.instanceId, signingKeyEpoch: root.signingKeyEpoch,
                    publicKey: root.publicKey, deviceKeySha256: device
                ),
                // Work that waits for the clock is still listed in the status.
                nowMilliseconds: intake.clockIsBehind ? history.issuedAtFloor : now
            )
            let digest = try Self.payloadDigest(document)
            guard history.admits(issuedAt: payload.issuedAt, digest: digest) else {
                throw ScriptWorkRefusalV1(code: Vocabulary.refusalOlderThanAccepted)
            }
            if history.issuedAtFloor != payload.issuedAt || history.payloadDigest != digest {
                history.issuedAtFloor = payload.issuedAt
                history.payloadDigest = digest
                try state.save(history, as: ScriptRunnerPaths.history)
            }
            intake.history = history
            intake.payload = payload
        } catch let refusal as ScriptWorkRefusalV1 {
            intake.lastRefusal = refusal.code
            if refusal.code == Vocabulary.refusalSignatureInvalid || refusal.code == Vocabulary.refusalWrongServer {
                intake.trustState = Vocabulary.trustStateServerNotTrusted
            }
        }
        return intake
    }

    /// The payload text has one spelling, so its digest names the payload whatever the signature.
    private static func payloadDigest(_ document: Data) throws -> String {
        struct Envelope: Decodable { let payload: String }
        let payload = try JSONDecoder().decode(Envelope.self, from: document).payload
        return DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(Data(SHA256.hash(data: Data(payload.utf8))))
    }
}
