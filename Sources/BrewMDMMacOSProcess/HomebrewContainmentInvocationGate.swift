import Darwin
import Foundation
import Synchronization

package protocol HomebrewContainmentInvocationLease: AnyObject, Sendable {
    func release()
}

package protocol HomebrewContainmentInvocationGating: Sendable {
    func acquire() throws -> any HomebrewContainmentInvocationLease
}

package struct DarwinHomebrewContainmentInvocationGate:
    HomebrewContainmentInvocationGating, Sendable
{
    private static let productionDirectory = "/private/var/db/brewmdm"
    private static let lockName = ".homebrew-containment.v1.lock"

    /// How long a user's forwarded local change waits for the lock before it
    /// is refused as busy (macos-agent #668). The scheduled check holds the
    /// lock only to flush a retained report and to remediate, never while it
    /// reads policy and state, so a local change that meets it runs as soon as
    /// the check ends; a change that really is in flight outlasts this bound
    /// and still gets the busy refusal.
    package static let localChangeWaitLimit: Duration = .seconds(30)

    private static let pollMicroseconds: useconds_t = 50_000

    private let directory: String
    private let expectedOwnerID: uid_t
    private let expectedGroupID: gid_t
    private let waitLimit: Duration

    /// Refuses at once when another run holds the lock. The scheduled check,
    /// remote operations and managed scripts use this one.
    package init() {
        directory = Self.productionDirectory
        expectedOwnerID = geteuid()
        expectedGroupID = getegid()
        waitLimit = .zero
    }

    /// Waits up to `waitingUpTo` for the lock before refusing. A user's local
    /// change uses this so it queues behind a short scheduled check. The wait
    /// blocks the calling thread, which is the containment process's only work.
    package init(waitingUpTo waitLimit: Duration) {
        directory = Self.productionDirectory
        expectedOwnerID = geteuid()
        expectedGroupID = getegid()
        self.waitLimit = waitLimit
    }

    package init(
        testDirectory: String,
        expectedOwnerID: uid_t,
        expectedGroupID: gid_t,
        waitingUpTo waitLimit: Duration = .zero
    ) {
        directory = testDirectory
        self.expectedOwnerID = expectedOwnerID
        self.expectedGroupID = expectedGroupID
        self.waitLimit = waitLimit
    }

    package func acquire() throws -> any HomebrewContainmentInvocationLease {
        try acquire(onContention: {})
    }

    func acquire(onContention: () -> Void) throws -> any HomebrewContainmentInvocationLease {
        let directoryDescriptor = open(
            directory,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        )
        guard directoryDescriptor >= 0 else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        defer { _ = close(directoryDescriptor) }

        var directoryStatus = stat()
        guard fstat(directoryDescriptor, &directoryStatus) == 0,
              directoryStatus.st_mode & S_IFMT == S_IFDIR,
              directoryStatus.st_uid == expectedOwnerID,
              directoryStatus.st_gid == expectedGroupID,
              directoryStatus.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO) == S_IRWXU
        else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }

        let descriptor = openat(
            directoryDescriptor,
            Self.lockName,
            O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
            S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        var retained = false
        defer {
            if !retained { _ = close(descriptor) }
        }

        var lockStatus = stat()
        guard fstat(descriptor, &lockStatus) == 0,
              lockStatus.st_mode & S_IFMT == S_IFREG,
              lockStatus.st_uid == expectedOwnerID,
              lockStatus.st_gid == expectedGroupID,
              lockStatus.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)
                == S_IRUSR | S_IWUSR,
              lockStatus.st_nlink == 1
        else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }

        let deadline = ContinuousClock.now + waitLimit
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR { continue }
            guard code == EWOULDBLOCK else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            guard ContinuousClock.now < deadline else {
                throw HomebrewContainmentCoordinatorError.operationInProgress
            }
            onContention()
            usleep(Self.pollMicroseconds)
        }
        retained = true
        return DarwinHomebrewContainmentInvocationLease(descriptor: descriptor)
    }
}

private final class DarwinHomebrewContainmentInvocationLease:
    HomebrewContainmentInvocationLease, Sendable
{
    private let descriptor: Mutex<Int32>

    init(descriptor: Int32) {
        self.descriptor = Mutex(descriptor)
    }

    deinit {
        release()
    }

    func release() {
        descriptor.withLock { descriptor in
            guard descriptor >= 0 else { return }
            _ = flock(descriptor, LOCK_UN)
            _ = close(descriptor)
            descriptor = -1
        }
    }
}
