import BrewMDMManagedScript
import BrewMDMProtocol
import Foundation

/// Finished results, one file each. Root writes and deletes them. The service account's group may
/// read them, and nothing that account writes can make one go.
struct ScriptRunnerResults: Sendable {
    /// A local guard, not a protocol bound.
    static let maximumCount = 256

    let directory: ScriptRunnerDirectory
    let owner: ScriptRunnerOwner

    /// The name says enough to keep or delete the file without reading it.
    private struct Item {
        let name: String
        let writtenAt: UInt64
        let isRecurring: Bool
        let runId: String

        init(writtenAt: UInt64, isRecurring: Bool, runId: String) {
            let digits = String(writtenAt)
            let padded = String(repeating: "0", count: max(0, 13 - digits.count)) + digits
            name = "\(padded).\(isRecurring ? "recurring" : "single").\(runId).json"
            self.writtenAt = writtenAt
            self.isRecurring = isRecurring
            self.runId = runId
        }

        init?(name: String) {
            let parts = name.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 4, parts[3] == "json", let writtenAt = UInt64(parts[0]),
                  parts[1] == "recurring" || parts[1] == "single"
            else { return nil }
            self.name = name
            self.writtenAt = writtenAt
            isRecurring = parts[1] == "recurring"
            runId = String(parts[2])
        }
    }

    private func items() throws -> [Item] {
        guard let names = ManagedScriptDirectory.entries(of: directory.descriptor) else {
            throw ScriptRunnerFileError.unavailable
        }
        return names.compactMap { Item(name: $0) }
    }

    func contains(runId: String) throws -> Bool {
        try items().contains { $0.runId == runId }
    }

    func save(_ run: ScriptWorkRunV1, isRecurring: Bool, now: UInt64) throws {
        let item = Item(writtenAt: now, isRecurring: isRecurring, runId: run.runId)
        try directory.replace(
            ScriptRunnerFileName(name: item.name, temporaryName: ScriptRunnerPaths.resultTemporaryFileName),
            with: try Self.encoded(run), owner: owner, mode: 0o640
        )
    }

    /// Deletes what the server would no longer take, then the oldest beyond the count, recurring
    /// ones first. Returns how many went for room, and how many run-once ones went for age: no later
    /// run replaces those.
    func prune(now: UInt64) throws -> UInt64 {
        var kept: [Item] = []
        var dropped: UInt64 = 0
        for item in try items() {
            if now > item.writtenAt, now - item.writtenAt > ScriptWorkLimitsV1.resultUploadMilliseconds {
                try directory.remove(item.name)
                if !item.isRecurring { dropped += 1 }
            } else {
                kept.append(item)
            }
        }
        let excess = kept.count - Self.maximumCount
        guard excess > 0 else { return dropped }
        kept.sort { first, second in
            if first.isRecurring != second.isRecurring { return first.isRecurring }
            return first.name < second.name
        }
        for item in kept.prefix(excess) { try directory.remove(item.name) }
        return dropped + UInt64(excess)
    }

    /// Text that the protocol refuses must not lose the fact that the script ran.
    private static func encoded(_ run: ScriptWorkRunV1) throws -> Data {
        if let data = try? ScriptWorkProtocolV1.encodeRun(run) { return data }
        var bare = run
        bare.attribute = nil
        bare.stdoutTruncated = bare.stdoutTruncated || !bare.stdout.isEmpty
        bare.stderrTruncated = bare.stderrTruncated || !bare.stderr.isEmpty
        bare.stdout = ""
        bare.stderr = ""
        return try ScriptWorkProtocolV1.encodeRun(bare)
    }
}
