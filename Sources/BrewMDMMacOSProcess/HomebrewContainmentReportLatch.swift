import BrewMDMProtocol
import Darwin
import Foundation

// Where a retained report came from decides who may deliver it. A remote report
// is delivered only through its journal; a record with no written origin reads
// as remote, so it can never reach the server without that witness.
package enum HomebrewContainmentReportOrigin: Equatable, Sendable {
    case localOrScheduled
    // A nil operation ID is a record that carries no origin.
    case remote(operationID: UUID?)
}

package struct HomebrewContainmentRetainedReport: Equatable, Sendable {
    package let report: HomebrewContainmentReportV1
    package let origin: HomebrewContainmentReportOrigin

    package init(
        report: HomebrewContainmentReportV1,
        origin: HomebrewContainmentReportOrigin
    ) {
        self.report = report
        self.origin = origin
    }
}

package protocol HomebrewContainmentReportLatching: Sendable {
    func pendingReport() throws -> HomebrewContainmentReportV1?
    func pendingRecord() throws -> HomebrewContainmentRetainedReport?
    func retain(_ report: HomebrewContainmentReportV1) throws
    func retain(
        _ report: HomebrewContainmentReportV1,
        origin: HomebrewContainmentReportOrigin
    ) throws
    func replace(
        _ current: HomebrewContainmentReportV1,
        with successor: HomebrewContainmentReportV1
    ) throws
    func clear(_ report: HomebrewContainmentReportV1) throws
}

extension HomebrewContainmentReportLatching {
    // A latch that stores no origin reads as remote, the fail-closed direction.
    package func pendingRecord() throws -> HomebrewContainmentRetainedReport? {
        guard let report = try pendingReport() else { return nil }
        return HomebrewContainmentRetainedReport(
            report: report,
            origin: .remote(operationID: nil)
        )
    }

    package func retain(
        _ report: HomebrewContainmentReportV1,
        origin: HomebrewContainmentReportOrigin
    ) throws {
        try retain(report)
    }
}

// An origin belongs to one execution. Refining a report keeps it; a report from
// another execution must not inherit a delivery route it was never granted.
private func retainedOrigin(
    replacing current: HomebrewContainmentRetainedReport,
    with successor: HomebrewContainmentReportV1
) -> HomebrewContainmentReportOrigin {
    current.report.executionId == successor.executionId
        ? current.origin
        : .remote(operationID: nil)
}

// The record is an optional one-line origin header followed by the unchanged
// report transport bytes. A record without the header is a report with no origin.
enum HomebrewContainmentRetainedReportCodec {
    private static let headerPrefix = Data("brewmdm-containment-report-origin.v1 ".utf8)
    private static let localValue = "local-or-scheduled"
    private static let remotePrefix = "remote "
    private static let canonicalUUIDBytes = 36
    private static let newline: UInt8 = 0x0A

    private static var maximumHeaderBytes: Int {
        headerPrefix.count + remotePrefix.utf8.count + canonicalUUIDBytes + 1
    }

    static var maximumRecordBytes: Int {
        Int(HomebrewContainmentReportV1Limits.ingressBytes) + maximumHeaderBytes
    }

    static func encode(
        reportBytes: Data,
        origin: HomebrewContainmentReportOrigin
    ) -> Data {
        let value: String
        switch origin {
        case .localOrScheduled:
            value = localValue
        case .remote(operationID: let operationID?):
            value = remotePrefix + operationID.uuidString.lowercased()
        case .remote(operationID: nil):
            return reportBytes
        }
        var record = headerPrefix
        record.append(contentsOf: value.utf8)
        record.append(newline)
        record.append(reportBytes)
        return record
    }

    static func decode(_ bytes: Data) throws -> HomebrewContainmentRetainedReport {
        let record = Data([UInt8](bytes))
        guard record.starts(with: headerPrefix) else {
            return HomebrewContainmentRetainedReport(
                report: try decodeReport(record),
                origin: .remote(operationID: nil)
            )
        }
        let valueStart = headerPrefix.count
        guard let lineEnd = record[valueStart...].firstIndex(of: newline),
              lineEnd < maximumHeaderBytes,
              let value = String(data: record[valueStart..<lineEnd], encoding: .utf8)
        else {
            throw HomebrewContainmentReportLatchError.invalidState
        }
        return HomebrewContainmentRetainedReport(
            report: try decodeReport(Data([UInt8](record[(lineEnd + 1)...]))),
            origin: try decodeOrigin(value)
        )
    }

    private static func decodeOrigin(
        _ value: String
    ) throws -> HomebrewContainmentReportOrigin {
        if value == localValue { return .localOrScheduled }
        guard value.hasPrefix(remotePrefix) else {
            throw HomebrewContainmentReportLatchError.invalidState
        }
        let text = String(value.dropFirst(remotePrefix.count))
        guard let operationID = UUID(uuidString: text),
              operationID.uuidString.lowercased() == text
        else {
            throw HomebrewContainmentReportLatchError.invalidState
        }
        return .remote(operationID: operationID)
    }

    private static func decodeReport(_ bytes: Data) throws -> HomebrewContainmentReportV1 {
        guard !bytes.isEmpty,
              bytes.count <= Int(HomebrewContainmentReportV1Limits.ingressBytes)
        else {
            throw HomebrewContainmentReportLatchError.invalidState
        }
        do {
            return try decodeHomebrewContainmentReportV1(bytes)
        } catch {
            throw HomebrewContainmentReportLatchError.invalidState
        }
    }
}

package enum HomebrewContainmentReportLatchError: Error, Equatable, Sendable {
    case invalidState
    case occupied
}

package enum HomebrewContainmentReportDeliveryError: Error, Equatable, Sendable {
    case invalidReport
    case invalidReceipt
}

package func encodeHomebrewContainmentReportTransportV1(
    _ report: HomebrewContainmentReportV1
) throws -> Data {
    do {
        _ = try buildHomebrewContainmentReportBytesV1(report)
        let encoded = try JSONEncoder().encode(report)
        guard var object = try JSONSerialization.jsonObject(with: encoded)
            as? [String: Any]
        else {
            throw HomebrewContainmentReportDeliveryError.invalidReport
        }
        if report.postStateDigest == nil {
            object["postStateDigest"] = NSNull()
        }
        let bytes = try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys]
        )
        guard bytes.count <= Int(HomebrewContainmentReportV1Limits.ingressBytes),
              try decodeHomebrewContainmentReportV1(bytes) == report
        else {
            throw HomebrewContainmentReportDeliveryError.invalidReport
        }
        return bytes
    } catch let error as HomebrewContainmentReportDeliveryError {
        throw error
    } catch {
        throw HomebrewContainmentReportDeliveryError.invalidReport
    }
}

package enum HomebrewContainmentComplianceProjectionV1: Equatable, Sendable {
    case compliant
    case nonCompliant
}

package struct HomebrewContainmentReportReceiptProjectionV1: Equatable, Sendable {
    package let acceptedAt: UInt64
    package let compliance: HomebrewContainmentComplianceProjectionV1
    package let outcome: HomebrewContainmentOutcomeV1?
}

@discardableResult
package func validateHomebrewContainmentReportReceiptV1(
    _ data: Data,
    executionID: String
) throws -> HomebrewContainmentReportReceiptProjectionV1 {
    do {
        guard data.count <= Int(HomebrewContainmentReportV1Limits.ingressBytes) else {
            throw HomebrewContainmentReportDeliveryError.invalidReceipt
        }
        try HomebrewContainmentReceiptJSON.validate(data)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["status", "receipt"],
              let status = object["status"] as? String,
              ["committed", "replayed"].contains(status),
              let receipt = object["receipt"] as? [String: Any],
              Set(receipt.keys).isSubset(of: ["executionId", "acceptedAt", "complianceStatus", "outcome"]),
              receipt["executionId"] as? String == executionID,
              UUID(uuidString: executionID)?.uuidString.lowercased() == executionID,
              let acceptedAt = receipt["acceptedAt"] as? String,
              let acceptedDate = canonicalContainmentReceiptDate(acceptedAt),
              let complianceStatus = receipt["complianceStatus"] as? String,
              ["compliant", "non-compliant"].contains(complianceStatus),
              let outcomeValue = receipt["outcome"] as? String?
        else {
            throw HomebrewContainmentReportDeliveryError.invalidReceipt
        }
        let outcome = outcomeValue.flatMap { HomebrewContainmentOutcomeV1(rawValue: $0) }
        guard outcomeValue == nil || outcome != nil else {
            throw HomebrewContainmentReportDeliveryError.invalidReceipt
        }
        let seconds = acceptedDate.timeIntervalSince1970
        guard seconds >= 0 else {
            throw HomebrewContainmentReportDeliveryError.invalidReceipt
        }
        return HomebrewContainmentReportReceiptProjectionV1(
            acceptedAt: UInt64(seconds.rounded(.down)),
            compliance: complianceStatus == "compliant" ? .compliant : .nonCompliant,
            outcome: outcome
        )
    } catch let error as HomebrewContainmentReportDeliveryError {
        throw error
    } catch {
        throw HomebrewContainmentReportDeliveryError.invalidReceipt
    }
}

private func canonicalContainmentReceiptDate(_ value: String) -> Date? {
    guard value.range(
        of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z$"#,
        options: .regularExpression
    ) != nil
    else {
        return nil
    }
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = value.contains(".")
        ? [.withInternetDateTime, .withFractionalSeconds]
        : [.withInternetDateTime]
    return formatter.date(from: value)
}

package struct HomebrewContainmentOneShotReportSink:
    HomebrewContainmentReportSinking, Sendable
{
    private let attemptDelivery: @Sendable (HomebrewContainmentReportV1) async throws -> Void

    package init(
        attempt: @escaping @Sendable (HomebrewContainmentReportV1) async throws -> Void
    ) {
        attemptDelivery = attempt
    }

    package func submit(_ report: HomebrewContainmentReportV1) async throws {
        try await attemptDelivery(report)
    }
}

package final class VolatileHomebrewContainmentReportLatch:
    HomebrewContainmentReportLatching, @unchecked Sendable
{
    private let lock = NSLock()
    private var record: HomebrewContainmentRetainedReport?

    package init() {}

    package func pendingReport() -> HomebrewContainmentReportV1? {
        lock.withLock { record?.report }
    }

    package func pendingRecord() -> HomebrewContainmentRetainedReport? {
        lock.withLock { record }
    }

    package func retain(_ report: HomebrewContainmentReportV1) throws {
        try retain(report, origin: .remote(operationID: nil))
    }

    package func retain(
        _ report: HomebrewContainmentReportV1,
        origin: HomebrewContainmentReportOrigin
    ) throws {
        try lock.withLock {
            guard record == nil else {
                throw HomebrewContainmentReportLatchError.occupied
            }
            record = HomebrewContainmentRetainedReport(report: report, origin: origin)
        }
    }

    package func clear(_ report: HomebrewContainmentReportV1) throws {
        try lock.withLock {
            guard record?.report == report else {
                throw HomebrewContainmentReportLatchError.invalidState
            }
            record = nil
        }
    }

    package func replace(
        _ current: HomebrewContainmentReportV1,
        with successor: HomebrewContainmentReportV1
    ) throws {
        try lock.withLock {
            guard let retained = record, retained.report == current else {
                throw HomebrewContainmentReportLatchError.invalidState
            }
            record = HomebrewContainmentRetainedReport(
                report: successor,
                origin: retainedOrigin(replacing: retained, with: successor)
            )
        }
    }
}

package final class DarwinHomebrewContainmentReportLatch:
    HomebrewContainmentReportLatching, @unchecked Sendable
{
    private static let productionDirectory = "/private/var/db/brewmdm"
    private static let recordName = "homebrew-containment-report.v1.pending"
    private static let temporaryName = ".homebrew-containment-report.v1.pending.tmp"
    private static let lockName = ".homebrew-containment-report.v1.pending.lock"
    private static let processLock = NSLock()

    private let directory: String
    private let expectedOwnerID: uid_t
    private let expectedGroupID: gid_t

    package init() {
        directory = Self.productionDirectory
        expectedOwnerID = geteuid()
        expectedGroupID = getegid()
    }

    package init(
        testDirectory: String,
        expectedOwnerID: uid_t,
        expectedGroupID: gid_t
    ) {
        directory = testDirectory
        self.expectedOwnerID = expectedOwnerID
        self.expectedGroupID = expectedGroupID
    }

    package func pendingReport() throws -> HomebrewContainmentReportV1? {
        try pendingRecord()?.report
    }

    package func pendingRecord() throws -> HomebrewContainmentRetainedReport? {
        try withExclusiveLock { directoryDescriptor in
            try readRecord(directoryDescriptor: directoryDescriptor)
        }
    }

    package func retain(_ report: HomebrewContainmentReportV1) throws {
        try retain(report, origin: .remote(operationID: nil))
    }

    package func retain(
        _ report: HomebrewContainmentReportV1,
        origin: HomebrewContainmentReportOrigin
    ) throws {
        let record = HomebrewContainmentRetainedReport(report: report, origin: origin)
        let bytes = try encodedRecord(record)
        try withExclusiveLock { directoryDescriptor in
            guard try readRecord(directoryDescriptor: directoryDescriptor) == nil else {
                throw HomebrewContainmentReportLatchError.occupied
            }
            try publish(
                bytes,
                record: record,
                directoryDescriptor: directoryDescriptor,
                replacingExisting: false
            )
        }
    }

    package func clear(_ report: HomebrewContainmentReportV1) throws {
        try withExclusiveLock { directoryDescriptor in
            guard try readRecord(directoryDescriptor: directoryDescriptor)?.report == report,
                  unlinkat(directoryDescriptor, Self.recordName, 0) == 0,
                  fsync(directoryDescriptor) == 0,
                  try readRecord(directoryDescriptor: directoryDescriptor) == nil
            else {
                throw HomebrewContainmentReportLatchError.invalidState
            }
        }
    }

    package func replace(
        _ current: HomebrewContainmentReportV1,
        with successor: HomebrewContainmentReportV1
    ) throws {
        try withExclusiveLock { directoryDescriptor in
            guard let retained = try readRecord(directoryDescriptor: directoryDescriptor),
                  retained.report == current
            else {
                throw HomebrewContainmentReportLatchError.invalidState
            }
            let record = HomebrewContainmentRetainedReport(
                report: successor,
                origin: retainedOrigin(replacing: retained, with: successor)
            )
            try publish(
                try encodedRecord(record),
                record: record,
                directoryDescriptor: directoryDescriptor,
                replacingExisting: true
            )
        }
    }

    private func encodedRecord(_ record: HomebrewContainmentRetainedReport) throws -> Data {
        do {
            return HomebrewContainmentRetainedReportCodec.encode(
                reportBytes: try encodeHomebrewContainmentReportTransportV1(record.report),
                origin: record.origin
            )
        } catch {
            throw HomebrewContainmentReportLatchError.invalidState
        }
    }

    private func publish(
        _ bytes: Data,
        record: HomebrewContainmentRetainedReport,
        directoryDescriptor: Int32,
        replacingExisting: Bool
    ) throws {
        try removeSafeTemporaryRecord(directoryDescriptor: directoryDescriptor)
        let descriptor = openat(
            directoryDescriptor,
            Self.temporaryName,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY
                | O_RESOLVE_BENEATH,
            S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else {
            throw HomebrewContainmentReportLatchError.invalidState
        }
        var published = false
        defer {
            _ = close(descriptor)
            if !published {
                _ = unlinkat(directoryDescriptor, Self.temporaryName, 0)
            }
        }
        guard fchown(descriptor, expectedOwnerID, expectedGroupID) == 0,
              fchmod(descriptor, S_IRUSR | S_IWUSR) == 0,
              try isSafeRecord(descriptor)
        else {
            throw HomebrewContainmentReportLatchError.invalidState
        }
        try writeAll(bytes, descriptor: descriptor)
        guard fsync(descriptor) == 0 else {
            throw HomebrewContainmentReportLatchError.invalidState
        }
        let renameResult = replacingExisting
            ? renameat(
                directoryDescriptor,
                Self.temporaryName,
                directoryDescriptor,
                Self.recordName
            )
            : renameatx_np(
                directoryDescriptor,
                Self.temporaryName,
                directoryDescriptor,
                Self.recordName,
                UInt32(RENAME_EXCL)
            )
        guard renameResult == 0, fsync(directoryDescriptor) == 0 else {
            throw HomebrewContainmentReportLatchError.invalidState
        }
        published = true
        guard try readRecord(directoryDescriptor: directoryDescriptor) == record else {
            throw HomebrewContainmentReportLatchError.invalidState
        }
    }

    private func readRecord(
        directoryDescriptor: Int32
    ) throws -> HomebrewContainmentRetainedReport? {
        let descriptor = openat(
            directoryDescriptor,
            Self.recordName,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw HomebrewContainmentReportLatchError.invalidState
        }
        defer { _ = close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              status.st_mode & S_IFMT == S_IFREG,
              status.st_uid == expectedOwnerID,
              status.st_gid == expectedGroupID,
              status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)
                == S_IRUSR | S_IWUSR,
              status.st_nlink == 1,
              status.st_size > 0,
              status.st_size <= HomebrewContainmentRetainedReportCodec.maximumRecordBytes
        else {
            throw HomebrewContainmentReportLatchError.invalidState
        }
        var bytes = Data()
        var buffer = [UInt8](
            repeating: 0,
            count: HomebrewContainmentRetainedReportCodec.maximumRecordBytes
        )
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else {
                throw HomebrewContainmentReportLatchError.invalidState
            }
            if count == 0 { break }
            guard bytes.count
                <= HomebrewContainmentRetainedReportCodec.maximumRecordBytes - count
            else {
                throw HomebrewContainmentReportLatchError.invalidState
            }
            bytes.append(buffer, count: count)
        }
        return try HomebrewContainmentRetainedReportCodec.decode(bytes)
    }

    private func removeSafeTemporaryRecord(directoryDescriptor: Int32) throws {
        let descriptor = openat(
            directoryDescriptor,
            Self.temporaryName,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else {
            if errno == ENOENT { return }
            throw HomebrewContainmentReportLatchError.invalidState
        }
        defer { _ = close(descriptor) }
        guard try isSafeRecord(descriptor),
              unlinkat(directoryDescriptor, Self.temporaryName, 0) == 0,
              fsync(directoryDescriptor) == 0
        else {
            throw HomebrewContainmentReportLatchError.invalidState
        }
    }

    private func isSafeRecord(_ descriptor: Int32) throws -> Bool {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw HomebrewContainmentReportLatchError.invalidState
        }
        return status.st_mode & S_IFMT == S_IFREG
            && status.st_uid == expectedOwnerID
            && status.st_gid == expectedGroupID
            && status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)
                == S_IRUSR | S_IWUSR
            && status.st_nlink == 1
    }

    private func writeAll(_ bytes: Data, descriptor: Int32) throws {
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(
                    descriptor,
                    buffer.baseAddress!.advanced(by: offset),
                    buffer.count - offset
                )
                if count < 0, errno == EINTR { continue }
                guard count > 0 else {
                    throw HomebrewContainmentReportLatchError.invalidState
                }
                offset += count
            }
        }
    }

    private func withExclusiveLock<Result>(
        _ body: (Int32) throws -> Result
    ) throws -> Result {
        Self.processLock.lock()
        defer { Self.processLock.unlock() }
        return try withDirectory { directoryDescriptor in
            let descriptor = try openLock(directoryDescriptor: directoryDescriptor)
            defer { _ = close(descriptor) }
            while flock(descriptor, LOCK_EX) != 0 {
                guard errno == EINTR else {
                    throw HomebrewContainmentReportLatchError.invalidState
                }
            }
            defer { _ = flock(descriptor, LOCK_UN) }
            return try body(directoryDescriptor)
        }
    }

    private func openLock(directoryDescriptor: Int32) throws -> Int32 {
        var descriptor = openat(
            directoryDescriptor,
            Self.lockName,
            O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY
                | O_RESOLVE_BENEATH,
            S_IRUSR | S_IWUSR
        )
        if descriptor >= 0 {
            guard fchown(descriptor, expectedOwnerID, expectedGroupID) == 0,
                  fchmod(descriptor, S_IRUSR | S_IWUSR) == 0
            else {
                _ = close(descriptor)
                throw HomebrewContainmentReportLatchError.invalidState
            }
        } else if errno == EEXIST {
            descriptor = openat(
                directoryDescriptor,
                Self.lockName,
                O_RDWR | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
            )
        }
        guard descriptor >= 0, try isSafeRecord(descriptor) else {
            if descriptor >= 0 { _ = close(descriptor) }
            throw HomebrewContainmentReportLatchError.invalidState
        }
        return descriptor
    }

    private func withDirectory<Result>(_ body: (Int32) throws -> Result) throws -> Result {
        let descriptor = open(
            directory,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        )
        guard descriptor >= 0 else {
            throw HomebrewContainmentReportLatchError.invalidState
        }
        defer { _ = close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              status.st_mode & S_IFMT == S_IFDIR,
              status.st_uid == expectedOwnerID,
              status.st_gid == expectedGroupID,
              status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO) == S_IRWXU
        else {
            throw HomebrewContainmentReportLatchError.invalidState
        }
        return try body(descriptor)
    }

}

private struct HomebrewContainmentReceiptJSON {
    private let source: String
    private var index: String.Index
    private var nodes: UInt64 = 0

    private init(source: String) {
        self.source = source
        index = source.startIndex
    }

    static func validate(_ data: Data) throws {
        guard let source = String(data: data, encoding: .utf8),
              !source.hasPrefix("\u{feff}")
        else {
            throw HomebrewContainmentReportDeliveryError.invalidReceipt
        }
        var parser = Self(source: source)
        try parser.skipWhitespace()
        try parser.parseValue(containerDepth: 0)
        try parser.skipWhitespace()
        guard parser.index == source.endIndex else {
            throw HomebrewContainmentReportDeliveryError.invalidReceipt
        }
    }

    private mutating func skipWhitespace() throws {
        while index < source.endIndex, source[index].isWhitespace {
            index = source.index(after: index)
        }
    }

    private mutating func parseValue(containerDepth: UInt64) throws {
        nodes += 1
        guard nodes <= HomebrewContainmentReportV1Limits.aggregateJsonNodes,
              index < source.endIndex
        else {
            throw HomebrewContainmentReportDeliveryError.invalidReceipt
        }
        switch source[index] {
        case "{": try parseObject(parentDepth: containerDepth)
        case "[": try parseArray(parentDepth: containerDepth)
        case "\"": _ = try parseString()
        default: try parsePrimitive()
        }
    }

    private mutating func parseObject(parentDepth: UInt64) throws {
        let depth = parentDepth + 1
        guard depth <= HomebrewContainmentReportV1Limits.nestingDepth else {
            throw HomebrewContainmentReportDeliveryError.invalidReceipt
        }
        index = source.index(after: index)
        try skipWhitespace()
        var keys = Set<String>()
        if index < source.endIndex, source[index] == "}" {
            index = source.index(after: index)
            return
        }
        while true {
            let key = try parseString()
            guard keys.insert(key).inserted else {
                throw HomebrewContainmentReportDeliveryError.invalidReceipt
            }
            try skipWhitespace()
            guard index < source.endIndex, source[index] == ":" else {
                throw HomebrewContainmentReportDeliveryError.invalidReceipt
            }
            index = source.index(after: index)
            try skipWhitespace()
            try parseValue(containerDepth: depth)
            try skipWhitespace()
            guard index < source.endIndex else {
                throw HomebrewContainmentReportDeliveryError.invalidReceipt
            }
            if source[index] == "}" {
                index = source.index(after: index)
                return
            }
            guard source[index] == "," else {
                throw HomebrewContainmentReportDeliveryError.invalidReceipt
            }
            index = source.index(after: index)
            try skipWhitespace()
        }
    }

    private mutating func parseArray(parentDepth: UInt64) throws {
        let depth = parentDepth + 1
        guard depth <= HomebrewContainmentReportV1Limits.nestingDepth else {
            throw HomebrewContainmentReportDeliveryError.invalidReceipt
        }
        index = source.index(after: index)
        try skipWhitespace()
        if index < source.endIndex, source[index] == "]" {
            index = source.index(after: index)
            return
        }
        while true {
            try parseValue(containerDepth: depth)
            try skipWhitespace()
            guard index < source.endIndex else {
                throw HomebrewContainmentReportDeliveryError.invalidReceipt
            }
            if source[index] == "]" {
                index = source.index(after: index)
                return
            }
            guard source[index] == "," else {
                throw HomebrewContainmentReportDeliveryError.invalidReceipt
            }
            index = source.index(after: index)
            try skipWhitespace()
        }
    }

    private mutating func parseString() throws -> String {
        guard index < source.endIndex, source[index] == "\"" else {
            throw HomebrewContainmentReportDeliveryError.invalidReceipt
        }
        let start = index
        index = source.index(after: index)
        var escaped = false
        while index < source.endIndex {
            let character = source[index]
            index = source.index(after: index)
            if escaped {
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "\"" {
                guard let value = try? JSONSerialization.jsonObject(
                    with: Data(source[start..<index].utf8),
                    options: [.fragmentsAllowed]
                ) as? String
                else {
                    throw HomebrewContainmentReportDeliveryError.invalidReceipt
                }
                return value
            }
        }
        throw HomebrewContainmentReportDeliveryError.invalidReceipt
    }

    private mutating func parsePrimitive() throws {
        let start = index
        while index < source.endIndex,
              !source[index].isWhitespace,
              ![",", "]", "}"].contains(source[index])
        {
            index = source.index(after: index)
        }
        guard start != index,
              (try? JSONSerialization.jsonObject(
                with: Data(source[start..<index].utf8),
                options: [.fragmentsAllowed]
              )) != nil
        else {
            throw HomebrewContainmentReportDeliveryError.invalidReceipt
        }
    }
}
