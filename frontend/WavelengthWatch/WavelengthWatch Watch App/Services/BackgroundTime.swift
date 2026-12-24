import Foundation

/// Asks the system not to suspend the app while something short finishes.
enum BackgroundTime {
  static func hold<T: Sendable>(
    for reason: String, _ work: @Sendable () async throws -> T
  ) async rethrows -> T {
    let finished = DispatchSemaphore(value: 0)
    ProcessInfo.processInfo.performExpiringActivity(withReason: reason) { isExpiring in
      // The time lasts as long as this block does. When it runs out, the
      // system calls again to say so, and the first call has to return.
      if isExpiring {
        finished.signal()
      } else {
        finished.wait()
      }
    }
    defer { finished.signal() }
    return try await work()
  }
}
