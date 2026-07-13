import UIKit

/// Manager for the shared preview view singleton instance.
/// Prevents duplicate creation during SwiftUI updates by reusing existing view.
final class FilterMTKViewManager {
    
    // MARK: - Singleton
    
    static let shared = FilterMTKViewManager()
    
    // MARK: - Properties
    
    private(set) var currentView: FilterPreviewView?
    private let viewLock = NSLock()
    
    // MARK: - Initialization
    
    private init() {}
    
    // MARK: - Public Methods
    
    /// Get existing view or create new one if none exists.
    /// Thread-safe via lock.
    func getOrReuseView() -> FilterPreviewView {
        viewLock.lock()
        defer { viewLock.unlock() }
        
        if let existingView = currentView {
            return existingView
        }
        
        let view = FilterPreviewView()
        currentView = view
        return view
    }
    
    /// Force cleanup all resources in the managed view.
    /// Called during state transitions to ensure clean state.
    /// Note: This only clears textures and flushes cache, does NOT destroy Metal resources.
    func forceCleanup() {
        viewLock.lock()
        defer { viewLock.unlock() }
        
        currentView?.forceCleanup()
    }
    
    /// Release the managed view reference.
    /// Called when the view is no longer needed.
    /// Note: This performs full cleanup (destroys Metal resources) and clears the reference.
    func releaseView() {
        viewLock.lock()
        defer { viewLock.unlock() }
        
        currentView?.cleanup()
        currentView = nil
    }
}
