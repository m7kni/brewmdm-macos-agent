import BrewMDMDeviceIdentity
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

    private static func decodeResult(_ data: Data) throws -> HomebrewInventoryReportResult {
        do {
            guard data.count <= DeviceAuthenticationV2Limits.authenticationIngressBytes else {
                throw HomebrewInventoryReportError.terminal
            }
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

struct HomebrewInventoryReceiptJSONPreflight {
    private let source: String
    private let maximumNestingDepth: Int
    private let maximumNodes: Int
    private var index: String.Index
    private var nodes = 0

    private init(source: String, maximumNestingDepth: Int, maximumNodes: Int) {
        self.source = source
        self.maximumNestingDepth = maximumNestingDepth
        self.maximumNodes = maximumNodes
        index = source.startIndex
    }

    static func validate(_ data: Data, maximumNestingDepth: Int, maximumNodes: Int) throws {
        guard let source = String(data: data, encoding: .utf8), !source.hasPrefix("\u{feff}") else {
            throw HomebrewInventoryReportError.terminal
        }
        var parser = Self(source: source, maximumNestingDepth: maximumNestingDepth, maximumNodes: maximumNodes)
        try parser.skipWhitespace()
        try parser.parseValue(containerDepth: 0)
        try parser.skipWhitespace()
        guard parser.index == source.endIndex else { throw HomebrewInventoryReportError.terminal }
    }

    private mutating func skipWhitespace() throws {
        while index < source.endIndex, source[index].isWhitespace {
            index = source.index(after: index)
        }
    }

    private mutating func parseValue(containerDepth: Int) throws {
        nodes += 1
        guard nodes <= maximumNodes, index < source.endIndex else {
            throw HomebrewInventoryReportError.terminal
        }
        switch source[index] {
        case "{", "[":
            let depth = containerDepth + 1
            guard depth <= maximumNestingDepth else { throw HomebrewInventoryReportError.terminal }
            if source[index] == "{" {
                try parseObject(depth: depth)
            } else {
                try parseArray(depth: depth)
            }
        case "\"": _ = try parseString()
        default:
            while index < source.endIndex,
                !source[index].isWhitespace,
                ![",", "]", "}"].contains(source[index])
            {
                index = source.index(after: index)
            }
        }
    }

    private mutating func parseObject(depth: Int) throws {
        index = source.index(after: index)
        try skipWhitespace()
        var keys = Set<String>()
        if index < source.endIndex, source[index] == "}" {
            index = source.index(after: index)
            return
        }
        while true {
            let key = try parseString()
            guard keys.insert(key).inserted else { throw HomebrewInventoryReportError.terminal }
            try skipWhitespace()
            guard index < source.endIndex, source[index] == ":" else {
                throw HomebrewInventoryReportError.terminal
            }
            index = source.index(after: index)
            try skipWhitespace()
            try parseValue(containerDepth: depth)
            try skipWhitespace()
            guard index < source.endIndex else { throw HomebrewInventoryReportError.terminal }
            if source[index] == "}" {
                index = source.index(after: index)
                return
            }
            guard source[index] == "," else { throw HomebrewInventoryReportError.terminal }
            index = source.index(after: index)
            try skipWhitespace()
        }
    }

    private mutating func parseArray(depth: Int) throws {
        index = source.index(after: index)
        try skipWhitespace()
        if index < source.endIndex, source[index] == "]" {
            index = source.index(after: index)
            return
        }
        while true {
            try parseValue(containerDepth: depth)
            try skipWhitespace()
            guard index < source.endIndex else { throw HomebrewInventoryReportError.terminal }
            if source[index] == "]" {
                index = source.index(after: index)
                return
            }
            guard source[index] == "," else { throw HomebrewInventoryReportError.terminal }
            index = source.index(after: index)
            try skipWhitespace()
        }
    }

    private mutating func parseString() throws -> String {
        guard index < source.endIndex, source[index] == "\"" else {
            throw HomebrewInventoryReportError.terminal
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
                let literal = String(source[start ..< index])
                guard let decoded = try? JSONDecoder().decode(String.self, from: Data(literal.utf8)) else {
                    throw HomebrewInventoryReportError.terminal
                }
                return decoded
            }
        }
        throw HomebrewInventoryReportError.terminal
    }
}
