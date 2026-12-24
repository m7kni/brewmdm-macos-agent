import BrewMDMReportingTransport
import Darwin
import Foundation

package final class BrewCommandObservationSocket: @unchecked Sendable {
  package static let defaultPath = BrewCommandObservationV1.socketPath
  private static let defaultLockPath =
    "/private/var/db/brewmdm/.command-observation.v1.sock.lock"

  private struct SocketPathIdentity {
    let device: dev_t
    let inode: ino_t
  }

  private let lock = NSLock()
  private var descriptor: Int32
  private let path: String
  private let pathLock: String
  private let beforeExistingLockOpen: @Sendable () -> Void
  private let afterCloseIdentityCheck: @Sendable () -> Void
  private var boundPathIdentity: SocketPathIdentity?

  package init(
    path: String = defaultPath,
    pathLock: String? = nil,
    beforeExistingLockOpen: @escaping @Sendable () -> Void = {},
    afterCloseIdentityCheck: @escaping @Sendable () -> Void = {}
  ) throws {
    self.path = path
    self.pathLock = pathLock ?? (path == Self.defaultPath ? Self.defaultLockPath : "\(path).lock")
    self.beforeExistingLockOpen = beforeExistingLockOpen
    self.afterCloseIdentityCheck = afterCloseIdentityCheck
    descriptor = Darwin.socket(AF_UNIX, SOCK_DGRAM, 0)
    boundPathIdentity = nil
    guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    let descriptorFlags = fcntl(descriptor, F_GETFD)
    guard descriptorFlags >= 0,
      fcntl(descriptor, F_SETFD, descriptorFlags | FD_CLOEXEC) == 0
    else {
      let error = POSIXError(.init(rawValue: errno) ?? .EIO)
      close()
      throw error
    }

    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let maximumPathLength = MemoryLayout.size(ofValue: address.sun_path)
    let copied = withUnsafeMutableBytes(of: &address.sun_path) { destination in
      path.withCString { source in
        strlcpy(destination.baseAddress!.assumingMemoryBound(to: CChar.self), source, destination.count)
      }
    }
    guard copied < maximumPathLength else {
      close()
      throw POSIXError(.ENAMETOOLONG)
    }
    do {
      try withPathLock {
        var result = Self.bind(descriptor: descriptor, address: &address)
        if result != 0 {
          let bindError = POSIXErrorCode(rawValue: errno) ?? .EIO
          guard bindError == .EADDRINUSE,
            Self.isStaleSocket(path: path, address: address)
          else { throw POSIXError(bindError) }
          guard unlink(path) == 0 || errno == ENOENT else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
          }
          result = Self.bind(descriptor: descriptor, address: &address)
        }
        guard result == 0 else {
          throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        var metadata = stat()
        guard lstat(path, &metadata) == 0 else {
          throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        let identity = SocketPathIdentity(device: metadata.st_dev, inode: metadata.st_ino)
        guard chmod(path, 0o666) == 0 else {
          let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
          if Self.path(path, hasIdentity: identity) { _ = unlink(path) }
          throw error
        }
        boundPathIdentity = identity
      }
    } catch {
      let current = descriptor
      descriptor = -1
      if current >= 0 { Darwin.close(current) }
      throw error
    }
    let flags = fcntl(descriptor, F_GETFL)
    guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
      let error = POSIXError(.init(rawValue: errno) ?? .EIO)
      close()
      throw error
    }
  }

  deinit { close() }

  package func makeReceiver() -> BrewCommandObservationReceiver {
    lock.lock()
    defer { lock.unlock() }
    return BrewCommandObservationReceiver(readDescriptor: descriptor, receive: { [self] buffer in
      receive(into: buffer)
    }, close: { [weak self] in
      self?.close()
    })
  }

  private func receive(into buffer: UnsafeMutableRawBufferPointer) -> Int {
    lock.lock(); defer { lock.unlock() }
    guard descriptor >= 0 else { return -1 }
    return Darwin.recv(descriptor, buffer.baseAddress, buffer.count, 0)
  }

  package func close() {
    lock.lock()
    let current = descriptor
    let identity = boundPathIdentity
    descriptor = -1
    boundPathIdentity = nil
    if current >= 0, let identity {
      try? withPathLock {
        if Self.path(path, hasIdentity: identity) {
          afterCloseIdentityCheck()
          if Self.path(path, hasIdentity: identity) { _ = unlink(path) }
        }
      }
    }
    lock.unlock()
    guard current >= 0 else { return }
    Darwin.close(current)
  }

  private func withPathLock<Result>(_ body: () throws -> Result) throws -> Result {
    var lockDescriptor: Int32 = -1
    for attempt in 0..<3 {
      lockDescriptor = open(
        pathLock,
        O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
        S_IRUSR | S_IWUSR
      )
      if lockDescriptor >= 0 {
        guard fchmod(lockDescriptor, S_IRUSR | S_IWUSR) == 0 else {
          let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
          Darwin.close(lockDescriptor)
          throw error
        }
        break
      }
      guard errno == EEXIST else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
      beforeExistingLockOpen()
      lockDescriptor = open(pathLock, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
      if lockDescriptor >= 0 { break }
      guard errno == ENOENT, attempt < 2 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
    }
    guard lockDescriptor >= 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    defer { Darwin.close(lockDescriptor) }

    var metadata = stat()
    guard fstat(lockDescriptor, &metadata) == 0,
      (metadata.st_mode & S_IFMT) == S_IFREG,
      metadata.st_nlink == 1,
      metadata.st_uid == geteuid(),
      (metadata.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR
    else { throw POSIXError(.EACCES) }
    guard flock(lockDescriptor, LOCK_EX) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    defer { _ = flock(lockDescriptor, LOCK_UN) }
    return try body()
  }

  private static func bind(descriptor: Int32, address: inout sockaddr_un) -> Int32 {
    withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
  }

  private static func isStaleSocket(path: String, address: sockaddr_un) -> Bool {
    let probe = Darwin.socket(AF_UNIX, SOCK_DGRAM, 0)
    guard probe >= 0 else { return false }
    defer { Darwin.close(probe) }

    var probeAddress = address
    let result = withUnsafePointer(to: &probeAddress) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard result != 0,
      let error = POSIXErrorCode(rawValue: errno),
      error == .ECONNREFUSED || error == .ENOENT
    else { return false }

    var metadata = stat()
    guard lstat(path, &metadata) == 0 else { return false }
    return (metadata.st_mode & S_IFMT) == S_IFSOCK
  }

  private static func path(_ path: String, hasIdentity identity: SocketPathIdentity) -> Bool {
    var metadata = stat()
    guard lstat(path, &metadata) == 0 else { return false }
    return metadata.st_dev == identity.device && metadata.st_ino == identity.inode
  }
}

/// Retained daemon ownership of the unprivileged user-origin handoff. Neither
/// its drain loop nor its reporting cadence depends on operation offers.
package final class BrewCommandObservationRuntime: @unchecked Sendable {
  package typealias Sleeper = @Sendable (Duration) async throws -> Void
  package typealias Reporter = @Sendable (BrewCommandUserOriginStatus) async throws -> BrewCommandUserOriginReportOutcome?
  package typealias ReceiverFactory = @Sendable () -> BrewCommandObservationReceiver?
  package typealias RuntimeSurfaceDeclineReporter = @Sendable (BrewCommandUserOriginStatus) -> Void
  package typealias StatusProvider = @Sendable () -> BrewCommandUserOriginStatus

  private let receivers: BrewCommandObservationReceiverState
  private let recorder: BrewCommandTelemetryRecorder
  private let statusProvider: StatusProvider
  private let report: Reporter
  private let sleep: Sleeper
  private let jitter: @Sendable (UInt64) -> UInt64
  private let reportRuntimeSurfaceDecline: RuntimeSurfaceDeclineReporter

  package convenience init(
    makeReceiver: @escaping ReceiverFactory,
    recorder: BrewCommandTelemetryRecorder,
    status: BrewCommandUserOriginStatus,
    report: @escaping Reporter,
    jitter: @escaping @Sendable (UInt64) -> UInt64 = { UInt64.random(in: 0 ... $0) },
    sleep: @escaping Sleeper = { try await Task.sleep(for: $0) },
    reportRuntimeSurfaceDecline: @escaping RuntimeSurfaceDeclineReporter = { _ in }
  ) {
    self.init(
      makeReceiver: makeReceiver,
      recorder: recorder,
      statusProvider: { status },
      report: report,
      jitter: jitter,
      sleep: sleep,
      reportRuntimeSurfaceDecline: reportRuntimeSurfaceDecline
    )
  }

  package init(
    makeReceiver: @escaping ReceiverFactory,
    recorder: BrewCommandTelemetryRecorder,
    statusProvider: @escaping StatusProvider,
    report: @escaping Reporter,
    jitter: @escaping @Sendable (UInt64) -> UInt64 = { UInt64.random(in: 0 ... $0) },
    sleep: @escaping Sleeper = { try await Task.sleep(for: $0) },
    reportRuntimeSurfaceDecline: @escaping RuntimeSurfaceDeclineReporter = { _ in }
  ) {
    receivers = BrewCommandObservationReceiverState(makeReceiver: makeReceiver)
    self.recorder = recorder
    self.statusProvider = statusProvider
    self.report = report
    self.jitter = jitter
    self.sleep = sleep
    self.reportRuntimeSurfaceDecline = reportRuntimeSurfaceDecline
  }

  package func run() async {
    let initialStatus = statusProvider()
    if initialStatus == .available {
      _ = await receivers.bindIfNeeded()
    } else {
      reportRuntimeSurfaceDecline(initialStatus)
    }
    await withTaskGroup(of: Void.self) { group in
      group.addTask { [receivers, recorder] in
        for await _ in receivers.activity.stream {
          guard !Task.isCancelled else { return }
          await receivers.drainAndRecord(maximumDatagrams: 64, recorder: recorder)
        }
      }
      group.addTask { [receivers, recorder, report, sleep, jitter, statusProvider, reportRuntimeSurfaceDecline] in
        var ownerDisabled = false
        var lastStatus = initialStatus
        while !Task.isCancelled {
          let observedStatus = statusProvider()
          if observedStatus != .available {
            let isBound = await receivers.isBound
            if lastStatus == .available || isBound {
              await receivers.closeAndPurge(recorder: recorder)
            }
            if lastStatus != observedStatus {
              reportRuntimeSurfaceDecline(observedStatus)
            }
          }
          lastStatus = observedStatus
          let status: BrewCommandUserOriginStatus
          if observedStatus == .available, !(await receivers.isBound), !ownerDisabled {
            status = .handoffUnavailable
          } else {
            status = observedStatus
          }
          let result = try? await report(status)
          switch result {
          case .ownerDisabled:
            ownerDisabled = true
            await receivers.closeAndPurge(recorder: recorder)
          case .accepted:
            ownerDisabled = false
            if observedStatus == .available {
              _ = await receivers.reconcileAccepted(recorder: recorder)
            }
          case nil:
            break
          }
          let delay = result == nil ? DaemonRetryDelay.seconds(300, draw: jitter) : 300
          try? await sleep(.seconds(delay))
        }
      }
      await group.next()
      group.cancelAll()
    }
    await receivers.close()
  }
}

actor BrewCommandObservationReceiverState {
  private let makeReceiver: BrewCommandObservationRuntime.ReceiverFactory
  private var receiver: BrewCommandObservationReceiver?
  private var purgeRequired = false
  nonisolated let activity = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
  private var watch: ObservationReadWatch?

  init(makeReceiver: @escaping BrewCommandObservationRuntime.ReceiverFactory) {
    self.makeReceiver = makeReceiver
  }

  var isBound: Bool { receiver != nil }

  func bindIfNeeded() -> Bool {
    guard !purgeRequired else { return false }
    if receiver != nil { return true }
    guard let candidate = makeReceiver() else { return false }
    if let descriptor = candidate.readDescriptor {
      guard let watch = ObservationReadWatch(descriptor, activity.continuation) else {
        candidate.close()
        return false
      }
      self.watch = watch
    } else {
      // An in-memory receiver has its batch ready at construction.
      activity.continuation.yield()
    }
    receiver = candidate
    return true
  }

  func drainAndRecord(maximumDatagrams: Int, recorder: BrewCommandTelemetryRecorder) {
    guard !purgeRequired else { return }
    for observation in receiver?.drain(maximumDatagrams: maximumDatagrams) ?? [] {
      recorder.record(observation: observation)
    }
  }

  func closeAndPurge(recorder: BrewCommandTelemetryRecorder) {
    close()
    purgeRequired = true
    do {
      try recorder.purge()
      purgeRequired = false
    } catch {
      // The receiver remains closed. A later accepted control response retries
      // the durable purge before it may bind again.
    }
  }

  func reconcileAccepted(recorder: BrewCommandTelemetryRecorder) -> Bool {
    if purgeRequired {
      do {
        try recorder.purge()
        purgeRequired = false
      } catch {
        return false
      }
    }
    return bindIfNeeded()
  }

  func close() {
    watch?.cancel()
    watch = nil
    receiver?.close()
    receiver = nil
  }
}

/// Dispatch owns a duplicate until cancellation completes. The receiver can
/// close and rebind its original socket immediately, including during a drain.
private final class ObservationReadWatch: Sendable {
  private let source: DispatchSourceRead

  init?(_ descriptor: Int32, _ activity: AsyncStream<Void>.Continuation) {
    let watched = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
    guard watched >= 0 else { return nil }
    let queue = DispatchQueue.global(qos: .utility)
    source = DispatchSource.makeReadSource(fileDescriptor: watched, queue: queue)
    source.setCancelHandler { Darwin.close(watched) }
    source.setEventHandler { [weak self] in
      guard let self else { return }
      // Preserve the existing one-batch-per-second limit under sustained
      // traffic. A quiet socket has no outstanding timer after rearming.
      source.suspend()
      activity.yield()
      queue.asyncAfter(deadline: .now() + 1) { [self] in source.resume() }
    }
    source.activate()
  }

  func cancel() { source.cancel() }

  deinit { source.cancel() }
}
