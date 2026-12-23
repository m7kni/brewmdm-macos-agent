import Darwin
import Foundation

/// How App Auto-Patch 4.1.0's newest install of one label ended.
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
/// That page says what a receipt holds, but not under which keys. The label and
/// time therefore come from the name, and the outcome from the one member whose
/// value is one of the three published words. Anything else is unreadable.
/// `label-failures.json` has no published shape and is not read: each failure it
/// counts has a receipt.
struct AppAutoPatchInstallReceipts {
    private static let words: Set<String> = ["success", "failure", "skipped"]

    let directoryPath: String
    let maximumFileBytes: Int
    let owner: uid_t

    /// The newest install of the label, or nil when the directory shows none.
    func latest(label: String) -> AppAutoPatchInstallRecord? {
        guard !label.isEmpty,
              let listing = DarwinAppAutoPatchStateReader.jsonFileNames(inDirectory: directoryPath),
              listing.complete
        else { return nil }
        let installs = listing.names.compactMap { name in
            Self.installTime(name, label: label).map { (time: $0, name: name) }
        }
        guard let newest = installs.max(by: { $0.time < $1.time }) else { return nil }
        guard case .file(let data, _) = BoundedRegularFileReader.read(
            atPath: "\(directoryPath)/\(newest.name)",
            maximumBytes: maximumFileBytes,
            requireConfinedPath: true,
            requiredOwner: owner
        ) else {
            return AppAutoPatchInstallRecord(observedAt: newest.time, outcome: .unreadable)
        }
        return AppAutoPatchInstallRecord(observedAt: newest.time, outcome: Self.outcome(data))
    }

    private static func installTime(_ name: String, label: String) -> UInt64? {
        let prefix = "\(label)_", suffix = ".json"
        guard name.utf8.starts(with: prefix.utf8), name.hasSuffix(suffix) else { return nil }
        let digits = name.utf8.dropFirst(prefix.utf8.count).dropLast(suffix.utf8.count)
        guard !digits.isEmpty, digits.allSatisfy({ (0x30 ... 0x39).contains($0) }) else { return nil }
        return UInt64(String(decoding: digits, as: UTF8.self))
    }

    private static func outcome(_ data: Data) -> AppAutoPatchInstallRecord.Outcome {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              DarwinAppAutoPatchStateReader.hasUniqueTopLevelMembers(data, count: object.count)
        else { return .unreadable }
        let found = object.values.compactMap { $0 as? String }.filter(words.contains)
        guard found.count == 1, let word = found.first else { return .unreadable }
        return AppAutoPatchInstallRecord.Outcome(rawValue: word) ?? .unreadable
    }
}
