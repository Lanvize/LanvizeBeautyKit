
import Foundation
import os
#if canImport(Synchronization)
import Synchronization
#endif

public protocol Lock {
    func sync<Result>(_ fnc: () throws -> Result) rethrows -> Result
}

public func createLock() ->  Lock {
    #if canImport(Synchronization)
    if #available(iOS 18.0, macOS 15.0, tvOS 18.0, visionOS 2.0, *) {
        return MutexWrapper()
    }
    #endif
    if #available(iOS 16.0, macOS 13.0, tvOS 16.0, visionOS 1.0, *) {
        return OSAllocatedUnfairLock()
    }
    return NSLockWrapper()
}

#if canImport(Synchronization)

@available(iOS 18.0, macOS 15.0, tvOS 18.0, visionOS 2.0, *)
private final class MutexWrapper: Lock {
    private let mutex = Mutex(())
    @inline(__always)
    func sync<Result>(_ fnc: () throws -> Result) rethrows -> Result {
        try mutex.withLock { _ in
            try fnc() 
        }
    }
}

#endif

@available(iOS 16.0, macOS 13.0, tvOS 16.0, visionOS 1.0, *)
extension OSAllocatedUnfairLock: Lock where State == () {
    @inline(__always)
    public func sync<Result>(_ fnc: () throws -> Result) rethrows -> Result {
        try withLockUnchecked(fnc)
    }
}

private final class NSLockWrapper: Lock, @unchecked Sendable {
    private let lock: NSLock
    
    init() {
        lock = NSLock()
    }
    
    @inline(__always)
    func sync<Result>(_ fnc: () throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try fnc()
    }
}
