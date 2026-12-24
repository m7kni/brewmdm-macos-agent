import BrewMDMPolicy
import BrewMDMReportingTransport
import Darwin
import Foundation
import Synchronization
import Testing

private enum LockedStore: String, CaseIterable {
    case policy = ".policy-trust-state.v2.lock"
    case acknowledgement = ".policy-application-acknowledgements.v1.lock"
    case receipt = ".version-lock-application-receipts.v1.lock"
    case runtime = ".runtime-surface-status.v1.lock"
}

@Test("a daemon store releases its lock even while a child holds a copy", arguments: LockedStore.allCases)
private func daemonStoreReleasesInheritedLock(_ store: LockedStore) async throws {
    let directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
        .appending(path: "brewmdm-journal-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    try #require(chown(directory.path, geteuid(), getegid()) == 0)
    try #require(chmod(directory.path, S_IRWXU) == 0)

    let peer = open(directory.appending(path: store.rawValue).path, O_RDWR | O_CREAT | O_CLOEXEC, S_IRUSR | S_IWUSR)
    try #require(peer >= 0)
    defer { _ = close(peer) }
    let inherited = Mutex<Int32>(-1)
    defer { inherited.withLock { if $0 >= 0 { _ = close($0) } } }
    let observe: @Sendable (Int32) -> Void = { descriptor in
        inherited.withLock { $0 = fcntl(descriptor, F_DUPFD_CLOEXEC, 0) }
        let result = flock(peer, LOCK_EX | LOCK_NB)
        let code = errno
        #expect(result == -1 && code == EWOULDBLOCK)
    }

    switch store {
    case .policy:
        _ = try DarwinAtomicPolicyTrustStore(
            testDirectory: directory.path, expectedOwnerID: geteuid(), expectedGroupID: getegid(), onLock: observe
        ).currentRecord()
    case .acknowledgement:
        _ = try DarwinPolicyApplicationAcknowledgementJournal(testDirectory: directory, onLock: observe).pending()
    case .receipt:
        _ = try DarwinVersionLockApplicationReceiptJournal(testDirectory: directory, onLock: observe).pending()
    case .runtime:
        _ = try await DarwinRuntimeSurfaceStatusJournal(directory: directory.path, onLock: observe).current()
    }
    #expect(inherited.withLock { $0 >= 0 })
    #expect(flock(peer, LOCK_EX | LOCK_NB) == 0)
}
