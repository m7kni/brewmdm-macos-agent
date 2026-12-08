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

    package func acquire() throws -> any HomebrewContainmentInvocationLease {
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

        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            if errno == EWOULDBLOCK {
                throw HomebrewContainmentCoordinatorError.operationInProgress
            }
            throw HomebrewContainmentCoordinatorError.invalidState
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
