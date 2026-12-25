import Foundation

/// Runs work nobody is waiting for at a low priority, so that it uses little power and the efficiency cores.
/// Waiting for a task the usual way would raise it to the priority of whoever waits.
func atLowPriority<Value: Sendable>(_ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
    try await withCheckedThrowingContinuation { continuation in
        Task.detached(priority: .utility) {
            do { continuation.resume(returning: try await work()) } catch { continuation.resume(throwing: error) }
        }
    }
}
