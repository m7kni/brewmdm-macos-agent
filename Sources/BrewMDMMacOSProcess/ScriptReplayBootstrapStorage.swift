/// Local phases of script enrolment. Neither operation authorises admission.
package enum ScriptReplayBootstrapStorage {
    package enum Operation: Sendable {
        case preparePending
        case validate(publicationID: String)
    }

    package enum Refusal: Error, Equatable, Sendable {
        case historyMissing
        case historyInvalid
        case storageUnavailable
    }

    /// The caller supplies the verified binding and holds containment and binding leases.
    package static func reconcile(
        _ operation: Operation, directory: String, origin: String, instanceID: String, deviceID: String
    ) throws -> String {
        do {
            let identity = try ManagedScriptLedgerIdentity(origin: origin, instanceID: instanceID, deviceID: deviceID)
            switch operation {
            case .preparePending:
                return try DarwinManagedScriptRunLedger(directory: directory, binding: identity).prepareForFreshPending()
            case .validate(let publicationID):
                try DarwinManagedScriptRunLedger(
                    directory: directory, binding: identity, expectedPublicationID: publicationID
                ).validateExisting()
                return publicationID
            }
        } catch DarwinManagedScriptRunLedgerError.historyMissing {
            throw Refusal.historyMissing
        } catch DarwinManagedScriptRunLedgerError.historyInvalid {
            throw Refusal.historyInvalid
        } catch {
            // An uncertain write or capacity failure is not evidence of lost history.
            throw Refusal.storageUnavailable
        }
    }
}
