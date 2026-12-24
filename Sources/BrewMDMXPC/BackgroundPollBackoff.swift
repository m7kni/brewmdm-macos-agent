import Foundation

/// Delays for optional background reads in the Companion and its daemon.
/// Draw from the upper half of each window so an outage never increases
/// request frequency. Keep drawing fresh jitter at the fifteen-minute cap.
package struct BackgroundPollBackoff: Sendable {
  private let floor: Double
  private let random: @Sendable () -> Double
  private var lower: Double

  package init(floor: Double, random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }) {
    precondition(floor > 0 && floor <= 450)
    self.floor = floor
    self.lower = floor
    self.random = random
  }

  package mutating func failure() -> Duration {
    let delay = lower * (1 + random())
    lower = min(450, lower * 2)
    return .seconds(delay)
  }

  package mutating func reset() { lower = floor }
}
