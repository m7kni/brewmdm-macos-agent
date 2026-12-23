import BrewMDMProtocol
import Foundation

/// What one look at the work file found.
struct ScriptRunnerIntake: Sendable {
    var trustState: String
    /// The server key that this Mac trusts now, if any.
    var key: ScriptRunnerTrustedKey?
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
        let key: ScriptRunnerTrustedKey
        switch try await ScriptRunnerTrust(configuration: configuration, state: state).current() {
        case .refused(let trustState, let refusal): return .refused(state: trustState, refusal: refusal)
        case .trusted(let trusted): key = trusted
        }
        let root = key.root

        var history: ScriptRunnerHistory
        switch try state.load(ScriptRunnerPaths.history, as: ScriptRunnerHistory.self, version: ScriptRunnerHistory.currentVersion) {
        case .unknownVersion:
            return ScriptRunnerIntake(
                trustState: Vocabulary.trustStateReady, key: key, lastRefusal: Vocabulary.refusalStateVersionUnknown
            )
        case .value(let stored) where stored.instanceId == root.instanceId:
            history = stored
        case .value, .absent, .unreadable:
            history = ScriptRunnerHistory(
                instanceId: root.instanceId, nowMilliseconds: configuration.nowMilliseconds()
            )
            try state.save(history, as: ScriptRunnerPaths.history)
        }

        let now = configuration.nowMilliseconds()
        let stored = history
        history.see(nowMilliseconds: now)
        if history != stored { try state.save(history, as: ScriptRunnerPaths.history) }

        var intake = ScriptRunnerIntake(trustState: Vocabulary.trustStateReady, key: key, history: history)
        guard let publicKey = try? await configuration.devicePublicKey(),
              let device = try? ScriptWorkProtocolV1.deviceKeySHA256(
                  publicKey: DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(publicKey)
              )
        else {
            intake.trustState = Vocabulary.trustStateIdentityUnavailable
            return intake
        }

        let document: Data
        do {
            guard let data = try ScriptRunnerFile.read(
                path: configuration.workFile, maximumBytes: Int(ScriptWorkLimitsV1.envelopeBytes),
                owner: configuration.serviceAccount.userID, hasOneName: true
            ) else { return intake }
            document = data
        } catch {
            intake.lastRefusal = Vocabulary.refusalFileUnsafe
            return intake
        }

        let trust = ScriptWorkTrustV1(
            instanceId: root.instanceId, signingKeyEpoch: root.signingKeyEpoch,
            publicKey: root.publicKey, deviceKeySha256: device
        )
        do {
            let accepted = try Self.authenticate(document, trust, history, now)
            let payload = accepted.payload
            let digest = accepted.payloadSha256
            guard history.admits(issuedAt: payload.issuedAt, digest: digest) else {
                throw ScriptWorkRefusalV1(code: Vocabulary.refusalOlderThanAccepted)
            }
            history.accept(issuedAt: payload.issuedAt, digest: digest, nowMilliseconds: now)
            if history != intake.history { try state.save(history, as: ScriptRunnerPaths.history) }
            intake.history = history
            guard max(now, history.newestClock) < payload.expiresAt else {
                throw ScriptWorkRefusalV1(code: Vocabulary.refusalExpired)
            }
            intake.clockIsBehind = history.clockIsBehind(nowMilliseconds: now)
            intake.payload = payload
        } catch let refusal as ScriptWorkRefusalV1 {
            intake.lastRefusal = refusal.code
            if refusal.code == Vocabulary.refusalSignatureInvalid || refusal.code == Vocabulary.refusalWrongServer {
                intake.trustState = Vocabulary.trustStateServerNotTrusted
            }
        }
        return intake
    }

    /// The document already held is accepted under a clock that is behind it. It is then listed in
    /// the status as waiting, and starts nothing.
    private static func authenticate(
        _ document: Data, _ trust: ScriptWorkTrustV1, _ history: ScriptRunnerHistory, _ now: UInt64
    ) throws -> AuthenticatedScriptWorkV1 {
        do {
            return try ScriptWorkProtocolV1.authenticate(document, trust: trust, nowMilliseconds: now)
        } catch let refusal as ScriptWorkRefusalV1 where refusal.code == Vocabulary.refusalIssuedInFuture {
            let held = try ScriptWorkProtocolV1.authenticate(
                document, trust: trust, nowMilliseconds: history.issuedAtFloor
            )
            guard held.payloadSha256 == history.payloadDigest else { throw refusal }
            return held
        }
    }
}
