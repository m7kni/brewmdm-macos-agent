import BrewMDMXPC
import Foundation

enum BrewMDMAppStatus: Equatable, Sendable {
    case starting
    case awaitingApproval(BrewMDMEnrollmentPresentation)
    case enrolled
    case failedClosed
    case unavailable

    init(snapshot: BrewMDMDaemonStatusSnapshot) {
        switch snapshot.state {
        case .starting:
            self = .starting
        case .enrolled:
            self = .enrolled
        case .failedClosed:
            self = .failedClosed
        case .awaitingApproval:
            guard let locatorCode = snapshot.locatorCode,
                  let verificationURI = snapshot.verificationURI,
                  let expiresAt = snapshot.expiresAt
            else {
                self = .unavailable
                return
            }
            self = .awaitingApproval(BrewMDMEnrollmentPresentation(
                locatorCode: locatorCode,
                verificationURI: verificationURI,
                expiresAt: expiresAt,
                locatorRotated: snapshot.locatorRotated
            ))
        }
    }
}

struct BrewMDMEnrollmentPresentation: Equatable, Sendable {
    let locatorCode: String
    let verificationURI: String
    let expiresAt: UInt64
    let locatorRotated: Bool

    var verificationURL: URL? { URL(string: verificationURI) }
}

@MainActor
final class BrewMDMStatusViewModel: ObservableObject {
    @Published private(set) var status: BrewMDMAppStatus = .unavailable
    @Published private(set) var isRefreshing = false

    private let client: any BrewMDMDaemonStatusRequesting
    private var refreshGeneration = 0

    init(client: any BrewMDMDaemonStatusRequesting) {
        self.client = client
    }

    func refresh() async {
        refreshGeneration &+= 1
        let generation = refreshGeneration
        isRefreshing = true
        do {
            let snapshot = try await client.status()
            guard generation == refreshGeneration else { return }
            status = BrewMDMAppStatus(snapshot: snapshot)
        } catch {
            guard generation == refreshGeneration else { return }
            status = .unavailable
        }
        guard generation == refreshGeneration else { return }
        isRefreshing = false
    }
}

struct BrewMDMUnavailableStatusClient: BrewMDMDaemonStatusRequesting {
    func status() async throws -> BrewMDMDaemonStatusSnapshot {
        throw BrewMDMDaemonStatusClientError.connectionUnavailable
    }
}
