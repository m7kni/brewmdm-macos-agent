import Foundation

public struct ReportingRetryPolicy: Sendable {
    public static let maximumDelay: TimeInterval = 900

    private let now: @Sendable () -> Date
    private let random: @Sendable () -> Double

    public init(
        now: @escaping @Sendable () -> Date = Date.init,
        random: @escaping @Sendable () -> Double = { Double.random(in: 0 ..< 1) }
    ) {
        self.now = now
        self.random = random
    }

    public func delay(forRetryOrdinal retryOrdinal: Int, retryAfter: String?) -> TimeInterval {
        delay(
            forRetryOrdinal: retryOrdinal,
            minimumDelay: validRetryAfterDelay(retryAfter)
        )
    }

    public func delay(
        forRetryOrdinal retryOrdinal: Int,
        deviceSessionRetryAfter: DeviceSessionRetryAfter?
    ) -> TimeInterval {
        delay(
            forRetryOrdinal: retryOrdinal,
            minimumDelay: deviceSessionRetryAfter.map { TimeInterval($0.delaySeconds) }
        )
    }

    private func delay(
        forRetryOrdinal retryOrdinal: Int,
        minimumDelay: TimeInterval?
    ) -> TimeInterval {
        let exponent = max(0, retryOrdinal - 1)
        let exponentialCap = min(5 * pow(2, Double(exponent)), Self.maximumDelay)
        let jitter = min(max(random(), 0), 1) * exponentialCap
        return min(max(minimumDelay ?? 0, jitter), Self.maximumDelay)
    }

    private func validRetryAfterDelay(_ value: String?) -> TimeInterval? {
        guard let value else { return nil }
        if value.utf8.allSatisfy({ (0x30 ... 0x39).contains($0) }),
           (value == "0" || value.first != "0"),
           let seconds = TimeInterval(value),
           seconds <= Self.maximumDelay
        {
            return seconds
        }

        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        formatter.isLenient = false
        guard let date = formatter.date(from: value), formatter.string(from: date) == value else {
            return nil
        }
        let seconds = max(0, date.timeIntervalSince(now()))
        return seconds <= Self.maximumDelay ? seconds : nil
    }
}
