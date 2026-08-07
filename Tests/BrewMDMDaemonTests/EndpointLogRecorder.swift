import BrewMDMLogging
import Foundation

final class EndpointLogRecorder: BrewMDMEndpointLogging, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [BrewMDMEndpointLogRecord] = []

    var records: [BrewMDMEndpointLogRecord] {
        lock.withLock { stored }
    }

    func record(_ record: BrewMDMEndpointLogRecord) {
        lock.withLock { stored.append(record) }
    }
}
