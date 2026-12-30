import BrewMDMDeviceIdentity
import BrewMDMJSONPreflight
import BrewMDMProtocol
import CoreFoundation
import Foundation

public struct HomebrewInventoryReportReceipt: Equatable, Sendable {
    public let id: String
    public let collectedAt: String
    public let acceptedAt: String
    public let becameCurrent: Bool
}

public enum HomebrewInventoryReportStatus: Equatable, Sendable {
    case committed
    case replayed
}

public struct HomebrewInventoryReportResult: Equatable, Sendable {
    public let status: HomebrewInventoryReportStatus
    public let receipt: HomebrewInventoryReportReceipt
}

public enum HomebrewInventoryReportError: Error, Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    case invalidReport
    case requestTooLarge
    case terminal
    case unavailable
    case cancelled
    public var description: String {
        switch self {
        case .invalidReport: "invalid-report"
        case .requestTooLarge: "request-too-large"
        case .terminal: "terminal"
        case .unavailable: "unavailable"
        case .cancelled: "cancelled"
        }
    }
    public var debugDescription: String { description }
}

public struct HomebrewInventoryReportClient: Sendable {
    private let collect: @Sendable () async throws -> HomebrewInventorySnapshotV2
    private let sessionAcquirer: any DeviceSessionAcquiring
    private let transport: any AgentHTTPTransport
    private let retryPolicy: ReportingRetryPolicy
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    public init(
        collect: @escaping @Sendable () async throws -> HomebrewInventorySnapshotV2,
        sessionAcquirer: any DeviceSessionAcquiring,
        transport: any AgentHTTPTransport,
        retryPolicy: ReportingRetryPolicy = .init(),
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { delay in
            try await Task.sleep(for: .seconds(delay))
        }
    ) {
        self.collect = collect
        self.sessionAcquirer = sessionAcquirer
        self.transport = transport
        self.retryPolicy = retryPolicy
        self.sleep = sleep
    }

    public func report() async throws -> HomebrewInventoryReportResult {
        let bytes = try await retainedReportBytes()
        var uploadAttempts = 0
        var sawUnauthorized = false
        for acquisitionCycle in 1 ... 3 {
            if Task.isCancelled { throw HomebrewInventoryReportError.cancelled }
            let credential: DeviceSessionCredential
            do {
                credential = try await sessionAcquirer.acquireSession()
            } catch let error as DeviceSessionAcquisitionError {
                switch error {
                case .retryable(let retryAfter):
                    guard acquisitionCycle < 3 else {
                        throw HomebrewInventoryReportError.unavailable
                    }
                    try await sleepBeforeSessionRetry(
                        ordinal: acquisitionCycle,
                        retryAfter: retryAfter
                    )
                    continue
                case .terminal:
                    throw HomebrewInventoryReportError.terminal
                case .cancelled:
                    throw HomebrewInventoryReportError.cancelled
                }
            } catch is CancellationError {
                throw HomebrewInventoryReportError.cancelled
            } catch {
                if Task.isCancelled { throw HomebrewInventoryReportError.cancelled }
                throw HomebrewInventoryReportError.terminal
            }
            while uploadAttempts < 5 {
                if Task.isCancelled { throw HomebrewInventoryReportError.cancelled }
                uploadAttempts += 1
                do {
                    let response = try await transport.inventory(body: bytes, credential: credential)
                    switch response.statusCode {
                    case 200:
                        return try Self.decodeResult(response.body)
                    case 401:
                        await sessionAcquirer.invalidateSession(
                            rejectedCredential: credential
                        )
                        guard !sawUnauthorized, acquisitionCycle < 3 else {
                            throw HomebrewInventoryReportError.terminal
                        }
                        sawUnauthorized = true
                        break
                    case _ where response.isTemporarilyUnavailable && uploadAttempts < 5:
                        try await sleepBeforeRetry(
                            ordinal: uploadAttempts,
                            retryAfter: response.retryAfter
                        )
                        continue
                    case _ where response.isTemporarilyUnavailable:
                        throw HomebrewInventoryReportError.unavailable
                    default:
                        throw HomebrewInventoryReportError.terminal
                    }
                } catch let error as AgentHTTPTransportError
                    where error == .transportFailed && uploadAttempts < 5
                {
                    try await sleepBeforeRetry(ordinal: uploadAttempts, retryAfter: nil)
                    continue
                } catch let error as AgentHTTPTransportError {
                    if error == .cancelled {
                        throw HomebrewInventoryReportError.cancelled
                    }
                    if error == .transportFailed {
                        throw HomebrewInventoryReportError.unavailable
                    }
                    throw HomebrewInventoryReportError.terminal
                } catch is CancellationError {
                    throw HomebrewInventoryReportError.cancelled
                } catch let error as HomebrewInventoryReportError {
                    throw error
                } catch {
                    if Task.isCancelled { throw HomebrewInventoryReportError.cancelled }
                    throw HomebrewInventoryReportError.unavailable
                }
                break
            }
            if uploadAttempts == 5 { throw HomebrewInventoryReportError.unavailable }
        }
        throw HomebrewInventoryReportError.terminal
    }

    private func retainedReportBytes() async throws -> Data {
        let snapshot: HomebrewInventorySnapshotV2
        do {
            snapshot = try await collect()
            let bytes = try JSONEncoder().encode(snapshot)
            guard bytes.count <= HomebrewInventoryLimits.maximumSnapshotV2EncodedBytes else {
                throw HomebrewInventoryReportError.requestTooLarge
            }
            let decoded = try HomebrewInventoryConformance.decodeSnapshotV2(from: bytes)
            try HomebrewInventoryConformance.verify(decoded)
            return bytes
        } catch let error as HomebrewInventoryReportError {
            throw error
        } catch is CancellationError {
            throw HomebrewInventoryReportError.cancelled
        } catch {
            if Task.isCancelled { throw HomebrewInventoryReportError.cancelled }
            throw HomebrewInventoryReportError.invalidReport
        }
    }

    private func sleepBeforeRetry(ordinal: Int, retryAfter: String?) async throws {
        do {
            try await sleep(retryPolicy.delay(forRetryOrdinal: ordinal, retryAfter: retryAfter))
        } catch is CancellationError {
            throw HomebrewInventoryReportError.cancelled
        } catch {
            if Task.isCancelled { throw HomebrewInventoryReportError.cancelled }
            throw HomebrewInventoryReportError.unavailable
        }
    }

    private func sleepBeforeSessionRetry(
        ordinal: Int,
        retryAfter: DeviceSessionRetryAfter?
    ) async throws {
        do {
            try await sleep(retryPolicy.delay(
                forRetryOrdinal: ordinal,
                deviceSessionRetryAfter: retryAfter
            ))
        } catch is CancellationError {
            throw HomebrewInventoryReportError.cancelled
        } catch {
            if Task.isCancelled { throw HomebrewInventoryReportError.cancelled }
            throw HomebrewInventoryReportError.unavailable
        }
    }

    static func decodeResult(_ data: Data) throws -> HomebrewInventoryReportResult {
        do {
            try HomebrewInventoryReceiptJSONPreflight.validate(
                data,
                maximumNestingDepth: DeviceAuthenticationV2Limits.nestingDepth,
                maximumNodes: DeviceAuthenticationV2Limits.aggregateJsonNodes
            )
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                Set(object.keys) == ["status", "receipt"],
                let statusValue = object["status"] as? String,
                let receipt = object["receipt"] as? [String: Any],
                Set(receipt.keys) == ["id", "collectedAt", "acceptedAt", "becameCurrent"],
                let id = receipt["id"] as? String,
                isCanonicalUUIDv4(id),
                let collectedAt = receipt["collectedAt"] as? String,
                isCanonicalTimestamp(collectedAt),
                let acceptedAt = receipt["acceptedAt"] as? String,
                isCanonicalTimestamp(acceptedAt),
                // Foundation also bridges JSON numbers 0 and 1 to Bool.
                let becameCurrent = receipt["becameCurrent"] as? NSNumber,
                CFGetTypeID(becameCurrent) == CFBooleanGetTypeID()
            else {
                throw HomebrewInventoryReportError.terminal
            }
            let status: HomebrewInventoryReportStatus
            switch statusValue {
            case "committed": status = .committed
            case "replayed": status = .replayed
            default: throw HomebrewInventoryReportError.terminal
            }
            return HomebrewInventoryReportResult(
                status: status,
                receipt: HomebrewInventoryReportReceipt(
                    id: id,
                    collectedAt: collectedAt,
                    acceptedAt: acceptedAt,
                    becameCurrent: becameCurrent.boolValue
                )
            )
        } catch let error as HomebrewInventoryReportError {
            throw error
        } catch {
            throw HomebrewInventoryReportError.terminal
        }
    }

    private static func isCanonicalUUIDv4(_ value: String) -> Bool {
        guard let uuid = UUID(uuidString: value), uuid.uuidString.lowercased() == value else {
            return false
        }
        return value.utf8.dropFirst(14).first == 0x34
    }

    private static func isCanonicalTimestamp(_ value: String) -> Bool {
        guard value.range(
            of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?Z\z"#,
            options: .regularExpression
        ) != nil
        else {
            return false
        }
        // Round-trip the calendar fields, without rounding fractional seconds.
        let wholeSeconds = String(value.prefix(19)) + "Z"
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        guard let date = formatter.date(from: wholeSeconds) else { return false }
        return formatter.string(from: date) == wholeSeconds
    }
}

enum HomebrewInventoryReceiptJSONPreflight {
    static func validate(_ data: Data, maximumNestingDepth: Int, maximumNodes: Int) throws {
        do {
            try StrictJSONPreflight.validate(
                data,
                maximumBytes: DeviceAuthenticationV2Limits.authenticationIngressBytes,
                maximumNestingDepth: maximumNestingDepth,
                maximumNodes: maximumNodes
            )
        } catch {
            throw HomebrewInventoryReportError.terminal
        }
    }
}
