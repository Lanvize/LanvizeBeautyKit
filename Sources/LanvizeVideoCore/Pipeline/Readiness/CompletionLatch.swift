import Foundation

/// 一次性广播闩锁：可被多个线程等待，`signal()` 后全部放行且此后永久放行。
///
/// 不用 `DispatchSemaphore`，因为一次 `signal` 只能放行一个等待者；
/// 同一帧可能被预览与编码两条消费路径同时等待。
final class CompletionLatch: @unchecked Sendable {
    private let condition = NSCondition()
    private var isSignaled = false

    init() {}

    func signal() {
        condition.lock()
        isSignaled = true
        condition.broadcast()
        condition.unlock()
    }

    var isComplete: Bool {
        condition.lock()
        defer { condition.unlock() }
        return isSignaled
    }

    /// 阻塞至被 signal 或超时。返回是否已完成。
    @discardableResult
    func wait(timeout: TimeInterval) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard !isSignaled else { return true }

        let deadline = Date(timeIntervalSinceNow: timeout)
        while !isSignaled {
            // NSCondition 存在虚假唤醒，须在循环里复查谓词。
            if !condition.wait(until: deadline) {
                return isSignaled
            }
        }
        return true
    }
}
