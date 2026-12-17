import BrewMDMEnrollmentTransport

/// Compares local ReaderBindingV1 samples at the start and end of a read.
/// A match is not device-channel provenance, a paired receipt, or a live origin check.
actor ReaderBindingMachineReceiver {
    enum Scope: Equatable, Sendable {
        case machine
        case user
        case unknown
    }

    struct Observation: Sendable {
        let scope: Scope
        let forced: Bool
        let fields: [String: String]?

        init(_ value: Any, scope: Scope, forced: Bool) {
            self.scope = scope
            self.forced = forced
            fields = value as? [String: String]
        }
    }

    /// Expected coordinates from outside the preference source. The key ID is
    /// held across the read, never read from the dictionary or treated as proof.
    struct Context: Equatable, Sendable {
        let reservedInstanceID: String
        let reservedDeviceID: String
        let reservedKeyID: String
        let enrolmentID: String
        let authenticationGeneration: String
    }

    final class Read: Sendable {
        fileprivate let context: Context

        fileprivate init(context: Context) {
            self.context = context
        }
    }

    private let readMachinePreference: @Sendable () -> Observation?
    private var pending: Read?

    /// The provider samples only ReaderBindingV1, not enrolment tokens or defaults.
    init(readMachinePreference: @escaping @Sendable () -> Observation?) {
        self.readMachinePreference = readMachinePreference
    }

    /// A new attempt supersedes any earlier read. No lock spans the caller's await.
    func begin(matching context: Context) -> Read? {
        invalidate()
        guard !Task.isCancelled, Self.canonicalUUID(context.reservedKeyID), matchesMachineRecord(context) else {
            return nil
        }
        let read = Read(context: context)
        pending = read
        return read
    }

    /// Consume the process-local read and sample again. This does not validate
    /// a reply or restore authority. Provenance, pairing and live origin checks stay separate.
    func finishLocalCheck(_ read: Read, matching currentContext: Context) -> Bool {
        guard pending === read else { return false }
        invalidate()
        return !Task.isCancelled && currentContext == read.context && matchesMachineRecord(currentContext)
    }

    /// Drop the pending observation when the caller observes lifecycle loss.
    func invalidate() {
        pending = nil
    }

    private func matchesMachineRecord(_ context: Context) -> Bool {
        guard let observation = readMachinePreference(), observation.scope == .machine, observation.forced,
              let fields = observation.fields, fields.count == 4,
              let instanceID = fields["instanceId"], let deviceID = fields["deviceId"],
              let enrolmentID = fields["enrolmentId"], let generation = fields["authenticationGeneration"],
              [instanceID, deviceID, enrolmentID, generation].allSatisfy(Self.canonicalUUID)
        else { return false }
        return instanceID == context.reservedInstanceID && deviceID == context.reservedDeviceID
            && enrolmentID == context.enrolmentID && generation == context.authenticationGeneration
    }

    private static func canonicalUUID(_ value: String) -> Bool {
        value != "00000000-0000-0000-0000-000000000000" && EnrollmentTransportCanonicalUUID.validate(value)
    }
}
