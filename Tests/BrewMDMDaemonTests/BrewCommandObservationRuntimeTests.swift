import Darwin
import Foundation
import Testing

@testable import BrewMDMDaemon

@Suite("brew command observation socket lifecycle")
struct BrewCommandObservationRuntimeTests {
  @Test("rebinds a stale path and removes it on clean close")
  func rebindsStalePathAndRemovesItOnCleanClose() throws {
    let path = temporaryObservationSocketPath()
    defer {
      _ = unlink(path)
      _ = unlink("\(path).lock")
    }

    let staleDescriptor = try bindRawDatagramSocket(at: path)
    Darwin.close(staleDescriptor)
    #expect(socketFileExists(at: path))

    let socket = try BrewCommandObservationSocket(path: path)
    #expect(socketFileExists(at: path))
    socket.close()

    #expect(!socketFileExists(at: path))
  }

  @Test("bind failure preserves another process's live listener")
  func bindFailurePreservesLiveListener() throws {
    let path = temporaryObservationSocketPath()
    defer {
      _ = unlink(path)
      _ = unlink("\(path).lock")
    }
    let liveDescriptor = try bindRawDatagramSocket(at: path)
    defer { Darwin.close(liveDescriptor) }

    var errorCode: POSIXErrorCode?
    do {
      let candidate = try BrewCommandObservationSocket(path: path)
      candidate.close()
    } catch let error as POSIXError {
      errorCode = error.code
    }

    #expect(errorCode == .EADDRINUSE)
    #expect(socketFileExists(at: path))
  }

  @Test("clean close preserves a replacement listener at the same path")
  func cleanClosePreservesReplacementListener() throws {
    let path = temporaryObservationSocketPath()
    defer {
      _ = unlink(path)
      _ = unlink("\(path).lock")
    }
    let owner = try BrewCommandObservationSocket(path: path)

    #expect(unlink(path) == 0)
    let replacementDescriptor = try bindRawDatagramSocket(at: path)
    defer { Darwin.close(replacementDescriptor) }

    owner.close()

    #expect(socketFileExists(at: path))
  }

  @Test("close serializes a replacement after identity verification")
  func closeSerializesReplacementAfterIdentityVerification() throws {
    let path = temporaryObservationSocketPath()
    let pathLock = "\(path).lock"
    defer {
      _ = unlink(path)
      _ = unlink(pathLock)
    }
    let contender = open(pathLock, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
    try #require(contender >= 0)
    defer { Darwin.close(contender) }
    let blocked = DispatchSemaphore(value: 0)
    let owner = try BrewCommandObservationSocket(
      path: path,
      pathLock: pathLock,
      unlinkOnClose: { socketPath in
        // Attempt the replacement on a separate open file description at
        // the exact point where close has checked the old socket's identity.
        if flock(contender, LOCK_EX | LOCK_NB) == -1, errno == EWOULDBLOCK {
          blocked.signal()
        }
        return Darwin.unlink(socketPath)
      }
    )
    owner.close()
    try #require(blocked.wait(timeout: .now()) == .success)
    try #require(flock(contender, LOCK_EX | LOCK_NB) == 0)
    defer { _ = flock(contender, LOCK_UN) }
    #expect(!socketFileExists(at: path))
    let replacement = try bindRawDatagramSocket(at: path)
    defer { Darwin.close(replacement) }
    #expect(socketFileExists(at: path))
  }

  @Test("retries when an existing path lock disappears before open")
  func retriesWhenExistingPathLockDisappearsBeforeOpen() throws {
    let path = temporaryObservationSocketPath()
    let pathLock = "\(path).lock"
    defer {
      _ = unlink(path)
      _ = unlink(pathLock)
    }
    let lockDescriptor = open(
      pathLock,
      O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
      S_IRUSR | S_IWUSR
    )
    #expect(lockDescriptor >= 0)
    guard lockDescriptor >= 0 else { return }
    Darwin.close(lockDescriptor)
    let removal = ExistingLockRemoval(path: pathLock)

    let socket = try BrewCommandObservationSocket(
      path: path,
      pathLock: pathLock,
      beforeExistingLockOpen: { removal.removeOnce() }
    )
    socket.close()

    #expect(removal.count == 1)
    #expect(!socketFileExists(at: path))
  }
}

private final class ExistingLockRemoval: @unchecked Sendable {
  private let path: String
  private let lock = NSLock()
  private(set) var count = 0

  init(path: String) { self.path = path }

  func removeOnce() {
    lock.lock(); defer { lock.unlock() }
    guard count == 0 else { return }
    if unlink(path) == 0 { count += 1 }
  }
}

private func temporaryObservationSocketPath() -> String {
  URL(fileURLWithPath: "/tmp", isDirectory: true)
    .appendingPathComponent("brewmdm-observation-\(UUID().uuidString).sock")
    .path
}

private func socketFileExists(at path: String) -> Bool {
  var metadata = stat()
  return lstat(path, &metadata) == 0
}

private func bindRawDatagramSocket(at path: String) throws -> Int32 {
  let descriptor = Darwin.socket(AF_UNIX, SOCK_DGRAM, 0)
  guard descriptor >= 0 else {
    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
  }

  var address = sockaddr_un()
  address.sun_family = sa_family_t(AF_UNIX)
  let copied = withUnsafeMutableBytes(of: &address.sun_path) { destination in
    path.withCString { source in
      strlcpy(
        destination.baseAddress!.assumingMemoryBound(to: CChar.self),
        source,
        destination.count
      )
    }
  }
  guard copied < MemoryLayout.size(ofValue: address.sun_path) else {
    Darwin.close(descriptor)
    throw POSIXError(.ENAMETOOLONG)
  }

  let result = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
  }
  guard result == 0 else {
    let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    Darwin.close(descriptor)
    throw error
  }
  return descriptor
}
