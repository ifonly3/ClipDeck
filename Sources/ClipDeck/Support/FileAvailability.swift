import Darwin
import Foundation

/// Checks that files still exist before restoring references to them.
///
/// File-system existence checks can stall for a long time on an unresponsive
/// network volume, so the checks run on a bounded background queue and the
/// caller waits only briefly. Anything not confirmed in time is reported as
/// unavailable rather than risking a frozen interface.
///
/// Uses `faccessat(..., F_OK, AT_SYMLINK_NOFOLLOW)` instead of `lstat` so
/// symlink semantics match while avoiding file-timestamp Required Reason APIs.
enum FileAvailability {
    struct Result: Equatable {
        /// Indexes of files that are missing or could not be confirmed in time.
        let unavailableIndexes: [Int]
        let timedOut: Bool
    }

    private static let checkQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.qiaoni.ClipDeck.FileAvailability"
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()

    static func check(_ urls: [URL], timeout: TimeInterval = 1.5) -> Result {
        guard !urls.isEmpty else { return Result(unavailableIndexes: [], timedOut: false) }
        let progress = Progress()
        let finished = DispatchSemaphore(value: 0)
        checkQueue.addOperation {
            for (index, url) in urls.enumerated() {
                guard !progress.isCancelled else { break }
                let exists = url.withUnsafeFileSystemRepresentation { path -> Bool in
                    guard let path else { return false }
                    return faccessat(AT_FDCWD, path, F_OK, AT_SYMLINK_NOFOLLOW) == 0
                }
                if !progress.record(index: index, exists: exists) {
                    break
                }
            }
            finished.signal()
        }
        let timedOut = finished.wait(timeout: .now() + timeout) == .timedOut
        if timedOut {
            progress.cancel()
        }
        let (checkedCount, missing) = progress.snapshot()
        let unchecked = timedOut ? Array(checkedCount..<urls.count) : []
        return Result(unavailableIndexes: missing + unchecked, timedOut: timedOut && !unchecked.isEmpty)
    }

    private final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var checkedCount = 0
        private var missing: [Int] = []
        private var cancelled = false

        var isCancelled: Bool {
            lock.withLock { cancelled }
        }

        func cancel() {
            lock.withLock { cancelled = true }
        }

        @discardableResult
        func record(index: Int, exists: Bool) -> Bool {
            lock.withLock {
                guard !cancelled else { return false }
                if !exists { missing.append(index) }
                checkedCount = index + 1
                return true
            }
        }

        func snapshot() -> (Int, [Int]) {
            lock.withLock { (checkedCount, missing) }
        }
    }
}
