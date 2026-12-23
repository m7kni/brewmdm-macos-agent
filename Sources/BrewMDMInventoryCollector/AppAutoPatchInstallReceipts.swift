import Darwin
import Foundation

/// How App Auto-Patch 4.1.0's newest install of one label at one version ended.
package struct AppAutoPatchInstallRecord: Equatable, Sendable {
    package enum Outcome: String, Sendable {
        case success, failure, skipped
        /// The receipt is there, but it cannot be trusted or understood.
        case unreadable
    }

    package let observedAt: UInt64
    package let outcome: Outcome

    package init(observedAt: UInt64, outcome: Outcome) {
        self.observedAt = observedAt
        self.outcome = outcome
    }
}

/// Reads the receipts that App Auto-Patch 4.1.0's root helper writes, one file
/// for each install, named `<label>_<Unix time>.json`:
/// https://appautopatch.app/operations/files-and-folders/
///
/// That page gives the name and says what a receipt holds. The keys are those of
/// `PatchingReceipt` in the 4.1.0 (160) package, the only build whose receipts
/// are read: `status` is the outcome and `targetVersion` the version the install
/// set out to reach, left out when it was not known. `label-failures.json` is not
/// read: each failure it counts has a receipt.
struct AppAutoPatchInstallReceipts {
    /// App Auto-Patch keeps this many receipts for each label.
    private static let keptPerLabel = 20

    let directoryPath: String
    let maximumFileBytes: Int
    let owner: uid_t

    /// The newest install of the label at the version, or nil when the directory
    /// shows none. A receipt for another version is passed over. One that cannot
    /// be read, or does not name its version, could be this one: it is unreadable.
    func latest(label: String, targetVersion: String) -> AppAutoPatchInstallRecord? {
        guard !label.isEmpty,
              let listing = DarwinAppAutoPatchStateReader.jsonFileNames(inDirectory: directoryPath),
              listing.complete
        else { return nil }
        let installs = listing.names.compactMap { name in
            Self.installTime(name, label: label).map { (time: $0, name: name) }
        }
        for install in installs.sorted(by: { $0.time > $1.time }).prefix(Self.keptPerLabel) {
            guard let receipt = readReceipt(named: install.name) else {
                return AppAutoPatchInstallRecord(observedAt: install.time, outcome: .unreadable)
            }
            if let version = receipt.targetVersion {
                guard version.utf8.elementsEqual(targetVersion.utf8) else { continue }
            } else if receipt.outcome != .skipped {
                return AppAutoPatchInstallRecord(observedAt: install.time, outcome: .unreadable)
            }
            return AppAutoPatchInstallRecord(observedAt: install.time, outcome: receipt.outcome)
        }
        return nil
    }

    private static func installTime(_ name: String, label: String) -> UInt64? {
        let prefix = "\(label)_", suffix = ".json"
        guard name.utf8.starts(with: prefix.utf8), name.hasSuffix(suffix) else { return nil }
        let digits = name.utf8.dropFirst(prefix.utf8.count).dropLast(suffix.utf8.count)
        guard !digits.isEmpty, digits.allSatisfy({ (0x30 ... 0x39).contains($0) }) else { return nil }
        return UInt64(Substring(digits))
    }

    private func readReceipt(named name: String) -> (outcome: AppAutoPatchInstallRecord.Outcome, targetVersion: String?)? {
        guard case .file(let data, _) = BoundedRegularFileReader.read(
            atPath: "\(directoryPath)/\(name)",
            maximumBytes: maximumFileBytes,
            requireConfinedPath: true,
            requiredOwner: owner
        ),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            DarwinAppAutoPatchStateReader.hasUniqueTopLevelMembers(data, count: object.count),
            let status = object["status"] as? String,
            let outcome = AppAutoPatchInstallRecord.Outcome(rawValue: status), outcome != .unreadable
        else { return nil }
        guard let member = object["targetVersion"] else { return (outcome, nil) }
        guard let version = member as? String else { return nil }
        return (outcome, version)
    }
}
