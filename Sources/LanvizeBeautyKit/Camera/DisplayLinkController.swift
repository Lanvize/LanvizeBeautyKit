import UIKit

/// Controller that encapsulates CADisplayLink lifecycle with automatic cleanup on deallocation.
/// Provides deterministic lifecycle management preventing displayLink leaks.
final class DisplayLinkController {

    // MARK: - Properties

    private var displayLink: CADisplayLink?
    private(set) var isRunning: Bool = false

    /// Weak reference to target to prevent retain cycles.
    /// If the target is deallocated, the display link will be invalidated.
    private weak var target: AnyObject?
    private let selector: Selector

    // MARK: - Initialization

    init(target: AnyObject, selector: Selector) {
        self.target = target
        self.selector = selector
    }

    deinit {
        stop()
    }

    // MARK: - Public Methods

    /// Start the display link if not already running.
    /// Subsequent calls while active are no-ops.
    func start() {
        guard !isRunning else { return }
        guard displayLink == nil else { return }
        guard target != nil else { return }

        displayLink = CADisplayLink(target: target!, selector: selector)
        displayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        displayLink?.add(to: .main, forMode: .common)
        isRunning = true
    }

    /// Stop the display link if running.
    /// Subsequent calls while inactive are no-ops.
    func stop() {
        guard isRunning else { return }

        displayLink?.invalidate()
        displayLink = nil
        isRunning = false
    }
}
