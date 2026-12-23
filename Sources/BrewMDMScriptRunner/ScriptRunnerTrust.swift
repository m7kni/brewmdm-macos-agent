import BrewMDMBuild
import BrewMDMProtocol
import CoreFoundation
import Foundation

/// The server key that root or a management profile set by hand.
enum ScriptRunnerPinReading: Equatable, Sendable {
    case absent
    /// Something is there that cannot be used. It blocks new work and never falls back.
    case malformed
    case pin(PolicyRootV1)
}

enum ScriptRunnerPin {
    private static let entries: Set<String> = ["schemaVersion", "instanceId", "origin", "keyEpoch", "publicKey"]

    /// The forced `PolicyTrust` dictionary. An ordinary preference is as good as absent.
    static func managed() -> ScriptRunnerPinReading {
        let domain = "\(BrewMDMAgentBuild.variant.productIdentifierPrefix).agent-trust" as CFString
        let key = "PolicyTrust" as CFString
        _ = CFPreferencesAppSynchronize(domain)
        let value = CFPreferencesCopyAppValue(key, domain)
        return classify(value, forced: CFPreferencesAppValueIsForced(key, domain))
    }

    static func classify(_ value: Any?, forced: Bool) -> ScriptRunnerPinReading {
        guard forced else { return .absent }
        guard let entries = value as? [String: Any], let root = policyRoot(entries) else { return .malformed }
        return .pin(root)
    }

    /// The recovery file. Only root can place it.
    static func file(path: String, owner: ScriptRunnerOwner) -> ScriptRunnerPinReading {
        do {
            guard let data = try ScriptRunnerFile.read(
                path: path, maximumBytes: Int(ScriptWorkLimitsV1.policyRootBytes),
                owner: owner.userID, group: owner.groupID, mode: 0o644
            ) else { return .absent }
            guard let entries = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let root = policyRoot(entries)
            else { return .malformed }
            return .pin(root)
        } catch {
            return .malformed
        }
    }

    /// The five values say the same as the server's own answer, so the protocol's rules check them.
    private static func policyRoot(_ values: [String: Any]) -> PolicyRootV1? {
        guard Set(values.keys) == entries,
              let schemaVersion = integer(values["schemaVersion"]),
              let instanceId = values["instanceId"] as? String,
              let origin = values["origin"] as? String,
              let epoch = integer(values["keyEpoch"]),
              let publicKey = values["publicKey"] as? String
        else { return nil }
        return ScriptRunnerTrustRecord.checked(PolicyRootV1(
            schemaVersion: schemaVersion, instanceId: instanceId, origin: origin,
            signingKeyEpoch: epoch, publicKey: publicKey
        ))
    }

    private static func integer(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return UInt64(exactly: number)
    }
}

/// The address an administrator set for enrolment. Only root or a management profile can set it.
enum ScriptRunnerServerAddress {
    static func managed() -> String? {
        let domain = "\(BrewMDMAgentBuild.variant.productIdentifierPrefix).daemon" as CFString
        let key = "ManagedEnrollment" as CFString
        _ = CFPreferencesAppSynchronize(domain)
        let value = CFPreferencesCopyAppValue(key, domain)
        guard CFPreferencesAppValueIsForced(key, domain) else { return nil }
        return usable((value as? [String: String])?["origin"])
    }

    /// As for the daemon, a file that exists wins, even when it cannot be used.
    static func configured(_ configuration: ScriptRunnerConfiguration) -> String? {
        do {
            guard let data = try ScriptRunnerFile.read(
                path: configuration.enrollmentFile, maximumBytes: Int(ScriptWorkLimitsV1.policyRootBytes),
                owner: configuration.root.userID, group: configuration.root.groupID, mode: 0o644
            ) else { return usable(configuration.managedAddress()) }
            let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return usable(fields?["origin"] as? String)
        } catch {
            return nil
        }
    }

    private static func usable(_ address: String?) -> String? {
        address.flatMap { EffectivePolicyProtocolV2.isCanonicalHTTPSOrigin($0) ? $0 : nil }
    }
}

/// The server this Mac takes scripts from. Only root can write the record.
struct ScriptRunnerTrustRecord: Codable, Equatable, Sendable {
    static let currentVersion = 1

    let schemaVersion: Int
    let root: PolicyRootV1

    init(root: PolicyRootV1) {
        schemaVersion = Self.currentVersion
        self.root = root
    }

    /// Nil unless the protocol accepts the values.
    static func checked(_ root: PolicyRootV1) -> PolicyRootV1? {
        guard let data = try? ScriptRunnerState.encode(root) else { return nil }
        return try? ScriptWorkProtocolV1.decodePolicyRoot(data)
    }
}

struct ScriptRunnerTrustedKey: Equatable, Sendable {
    let root: PolicyRootV1
    /// A management profile sets it now. The recovery file does not count.
    let pinned: Bool
}

enum ScriptRunnerTrustAnswer: Equatable, Sendable {
    case trusted(ScriptRunnerTrustedKey)
    case refused(state: String, refusal: String?)
}

/// Decides which server key counts. A pin decides alone and at once, and blocks work when it names
/// another server than the one this Mac is set to use. Without one, the key comes over TLS when there
/// is no record or the address changed, and never replaces a key that stands.
/// Nothing here reads a file that the service account can write.
struct ScriptRunnerTrust: Sendable {
    private typealias Vocabulary = ScriptWorkVocabularyV1

    let configuration: ScriptRunnerConfiguration
    let state: ScriptRunnerState

    func current() async throws -> ScriptRunnerTrustAnswer {
        let stored: PolicyRootV1?
        var recordIsUsable = true
        switch try state.load(ScriptRunnerPaths.trust, as: ScriptRunnerTrustRecord.self, version: ScriptRunnerTrustRecord.currentVersion) {
        case .absent:
            stored = nil
        case .unknownVersion:
            return .refused(state: Vocabulary.trustStateServerNotTrusted, refusal: Vocabulary.refusalStateVersionUnknown)
        case .unreadable:
            stored = nil
            recordIsUsable = false
        case .value(let record):
            stored = ScriptRunnerTrustRecord.checked(record.root)
            recordIsUsable = stored != nil
        }

        let address = ScriptRunnerServerAddress.configured(configuration)
        // The profile wins over the file, even when the profile cannot be used.
        let managed = configuration.managedPin()
        let pin = managed == .absent
            ? ScriptRunnerPin.file(path: configuration.pinFile, owner: configuration.root) : managed
        switch pin {
        case .malformed:
            return .refused(state: Vocabulary.trustStateServerNotTrusted, refusal: Vocabulary.refusalMalformed)
        case .pin(let root):
            guard address == nil || address == root.origin else {
                return .refused(state: Vocabulary.trustStateServerNotTrusted, refusal: Vocabulary.refusalWrongServer)
            }
            // The history belongs to the instance, so it stays when only the key changes.
            if stored != root { try save(root) }
            return .trusted(ScriptRunnerTrustedKey(root: root, pinned: managed != .absent))
        case .absent:
            break
        }

        // A damaged record is not a missing one: the network must not replace it.
        guard recordIsUsable else {
            return .refused(state: Vocabulary.trustStateServerNotTrusted, refusal: Vocabulary.refusalMalformed)
        }
        if let stored, address == nil || address == stored.origin {
            return .trusted(ScriptRunnerTrustedKey(root: stored, pinned: false))
        }
        guard let address else {
            return .refused(state: Vocabulary.trustStateServerAddressMissing, refusal: nil)
        }
        guard let answer = try? await configuration.fetchPolicyRoot(address),
              let root = try? ScriptWorkProtocolV1.decodePolicyRoot(answer),
              root.origin == address
        else { return .refused(state: Vocabulary.trustStateServerNotTrusted, refusal: nil) }
        // The history goes first. A crash between the two then asks the server again.
        try state.remove(ScriptRunnerPaths.history)
        try save(root)
        return .trusted(ScriptRunnerTrustedKey(root: root, pinned: false))
    }

    private func save(_ root: PolicyRootV1) throws {
        try state.save(ScriptRunnerTrustRecord(root: root), as: ScriptRunnerPaths.trust)
    }
}

/// Reads the server's public policy key. Its only authority is the TLS connection.
enum ScriptRunnerPolicyRootClient {
    enum Failure: Error { case address, answer }

    /// Only a test names `protocolClasses`, to stand in for the server.
    static func fetch(address: String, protocolClasses: [AnyClass] = []) async throws -> Data {
        guard EffectivePolicyProtocolV2.isCanonicalHTTPSOrigin(address),
              let url = URL(string: address + "/agent/v1/policy/root")
        else { throw Failure.address }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        if !protocolClasses.isEmpty { configuration.protocolClasses = protocolClasses }
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 30
        let session = URLSession(
            configuration: configuration, delegate: ScriptRunnerRedirectRefusal(), delegateQueue: nil
        )
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200, response.url == url else {
            throw Failure.answer
        }
        var body = Data()
        for try await byte in bytes {
            guard body.count < Int(ScriptWorkLimitsV1.policyRootBytes) else { throw Failure.answer }
            body.append(byte)
        }
        return body
    }
}

/// A redirect would let the first server name another one.
final class ScriptRunnerRedirectRefusal: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
