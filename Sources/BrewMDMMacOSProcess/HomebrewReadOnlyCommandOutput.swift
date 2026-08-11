import Foundation

struct HomebrewReadOnlyCommandOutputAccumulator: HomebrewProcessOutputAccumulating {
  private var gateway = HomebrewOperationOutputGateway()

  mutating func append(_ bytes: UnsafeRawBufferPointer, stream: HomebrewOutputStream) {
    gateway.consume(bytes, stream: stream)
  }

  func complete(status: Int32) -> HomebrewReadOnlyCommandExecution {
    let signal = status & 0x7f
    guard signal == 0 else {
      return HomebrewReadOnlyCommandExecution(
        capture: gateway.finish(termination: .terminated), exitStatus: nil
      )
    }
    let exitStatus = UInt64((status >> 8) & 0xff)
    return HomebrewReadOnlyCommandExecution(
      capture: gateway.finish(
        termination: exitStatus == 0 ? .succeeded : .exitedNonZero
      ),
      exitStatus: exitStatus
    )
  }

  func complete(error: MacOSHomebrewProcessError) -> HomebrewReadOnlyCommandExecution {
    let termination: HomebrewProcessTermination
    switch error {
    case .cancelled: termination = .cancelled
    case .timedOut: termination = .timedOut
    case .exitedNonZero: termination = .exitedNonZero
    case .terminatedBySignal: termination = .terminated
    case .unsupportedPlatform, .launchFailed, .stdoutLimitExceeded, .stderrLimitExceeded:
      termination = .ioFailed
    }
    return HomebrewReadOnlyCommandExecution(
      capture: gateway.finish(termination: termination), exitStatus: nil
    )
  }
}
