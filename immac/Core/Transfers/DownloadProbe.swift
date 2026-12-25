import Foundation
import Synchronization

/// Gives access to a running download's byte counts, without taking part in the download.
nonisolated final class DownloadProbe: NSObject, URLSessionTaskDelegate, Sendable {
    private let task = Mutex<URLSessionTask?>(nil)

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        self.task.withLock { $0 = task }
    }

    var received: Int64 { task.withLock { $0?.countOfBytesReceived } ?? 0 }
    /// `nil` when the server didn't say how large the file is.
    var expected: Int64? {
        let count = task.withLock { $0?.countOfBytesExpectedToReceive } ?? 0
        return count > 0 ? count : nil
    }
}
