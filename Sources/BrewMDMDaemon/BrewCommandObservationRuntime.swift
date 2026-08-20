import BrewMDMReportingTransport
import Darwin
import Foundation

package final class BrewCommandObservationSocket: @unchecked Sendable {
  package static let defaultPath = "/private/var/run/brewmdm/command-observation.v1.sock"

  private let lock = NSLock()
  private var descriptor: Int32
  private let path: String

  package init(path: String = defaultPath) throws {
    self.path = path
    descriptor = Darwin.socket(AF_UNIX, SOCK_DGRAM, 0)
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
    _ = unlink(path)
    let result = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard result == 0 else {
      let error = POSIXError(.init(rawValue: errno) ?? .EIO)
      close()
      throw error
    }
    guard chmod(path, 0o666) == 0 else {
      let error = POSIXError(.init(rawValue: errno) ?? .EIO)
      close()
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
    BrewCommandObservationReceiver(receive: { [self] buffer in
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
    descriptor = -1
    lock.unlock()
    guard current >= 0 else { return }
    Darwin.close(current)
    _ = unlink(path)
  }
}

/// Retained daemon ownership of the unprivileged user-origin handoff. Neither
/// its drain loop nor its reporting cadence depends on operation offers.
package final class BrewCommandObservationRuntime: @unchecked Sendable {
  package typealias Sleeper = @Sendable (Duration) async throws -> Void
  package typealias Reporter = @Sendable (BrewCommandUserOriginStatus) async throws -> BrewCommandUserOriginReportOutcome?
  package typealias ReceiverFactory = @Sendable () -> BrewCommandObservationReceiver?

  private let receivers: BrewCommandObservationReceiverState
  private let recorder: BrewCommandTelemetryRecorder
  private let baseStatus: BrewCommandUserOriginStatus
  private let report: Reporter
  private let sleep: Sleeper

  package init(
    makeReceiver: @escaping ReceiverFactory,
    recorder: BrewCommandTelemetryRecorder,
    status: BrewCommandUserOriginStatus,
    report: @escaping Reporter,
    sleep: @escaping Sleeper = { try await Task.sleep(for: $0) }
  ) {
    receivers = BrewCommandObservationReceiverState(makeReceiver: makeReceiver)
    self.recorder = recorder
    baseStatus = status
    self.report = report
    self.sleep = sleep
  }

  package func run() async {
    if baseStatus == .available {
      _ = await receivers.bindIfNeeded()
    }
    await withTaskGroup(of: Void.self) { group in
      group.addTask { [receivers, recorder, sleep] in
        while !Task.isCancelled {
          await receivers.drainAndRecord(maximumDatagrams: 64, recorder: recorder)
          try? await sleep(.seconds(1))
        }
      }
      group.addTask { [receivers, recorder, report, sleep, baseStatus] in
        var ownerDisabled = false
        while !Task.isCancelled {
          let status: BrewCommandUserOriginStatus
          if baseStatus == .available, !(await receivers.isBound), !ownerDisabled {
            status = .handoffUnavailable
          } else {
            status = baseStatus
          }
          switch try? await report(status) {
          case .ownerDisabled:
            ownerDisabled = true
            await receivers.closeAndPurge(recorder: recorder)
          case .accepted:
            ownerDisabled = false
            if baseStatus == .available {
              _ = await receivers.reconcileAccepted(recorder: recorder)
            }
          case nil:
            break
          }
          try? await sleep(.seconds(300))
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

  init(makeReceiver: @escaping BrewCommandObservationRuntime.ReceiverFactory) {
    self.makeReceiver = makeReceiver
  }

  var isBound: Bool { receiver != nil }

  func bindIfNeeded() -> Bool {
    guard !purgeRequired else { return false }
    if receiver == nil { receiver = makeReceiver() }
    return receiver != nil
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
    receiver?.close()
    receiver = nil
  }
}
