
import Foundation
import LanvizeVideoCore
import os.lock

@propertyWrapper
public struct Clamping<WrappedValue: Comparable> {
    let range: ClosedRange<WrappedValue>
    var value: WrappedValue
    
    public init(wrappedValue value: WrappedValue, _ range: ClosedRange<WrappedValue>) {
        self.value = min(max(range.lowerBound, value), range.upperBound)
        self.range = range
    }
    
    public var wrappedValue: WrappedValue {
        get {
            value
        }
        set {
            value = min(max(range.lowerBound, newValue), range.upperBound)
        }
    }
}

@propertyWrapper
class Locked<Value>:  @unchecked Sendable {
    private let lock: Lock
    private var value: Value

    init(wrappedValue: Value, lock: Lock = createLock()) {
        self.lock = lock
        self.value = wrappedValue
    }

    var wrappedValue: Value {
        @inline(__always) get { lock.sync { value } }
        @inline(__always) set { lock.sync { value = newValue } }
    }
    
    var projectedValue: Locked<Value> { self }

    @inline(__always) @discardableResult
    func withLock<Result>(_ fnc: (inout Value) throws -> Result) rethrows -> Result {
        try lock.sync {
            try fnc(&value)
        }
    }
}

@propertyWrapper
public struct Unique<T: Equatable> {
    private var value: T?
    
    public var wrappedValue: T? {
        get { value }
        set {
            if newValue != value {
                value = newValue
            }
        }
    }
    
    // 修正：使用入参 wrappedValue 初始化
    public init(wrappedValue: T?) {
        self.value = wrappedValue
    }
}


@propertyWrapper
public struct Validated<Value> {
    private var value: Value?
    private let validator: (Value) -> Bool
    
    public init(wrappedValue: Value, validator: @escaping (Value) -> Bool) {
        self.validator = validator
        self.value = validator(wrappedValue) ? wrappedValue : nil
        
    }
    
    public var wrappedValue: Value? {
        get { value }
        set {
            if let newValue, validator(newValue)  {
                value = newValue
            }else{
                value = nil
            }
        }
    }
}

@propertyWrapper
public struct UserDfaultsWrapper<T> {
    
    var key: String
    var defaultValue:T
    
    public var wrappedValue: T {
        get{
            UserDefaults.standard.object(forKey: key) as? T ?? defaultValue
        }
        nonmutating set{
            UserDefaults.standard.set(newValue, forKey: key)
        }
    
    }
    
    public init(_ key: String, defaultV: T) {
        self.key = key
        self.defaultValue = defaultV
        
    }
}

@propertyWrapper
struct UserDfaultsWrapperData<T: Codable> {

    private let key: String
    private let defaultValue: T
    private let defaults = UserDefaults.standard

    var wrappedValue: T {
        get {
           
            guard let data = defaults.data(forKey: key) else {
                return defaultValue
            }
            do {
                return try JSONDecoder().decode(T.self, from: data)
            } catch {
                return defaultValue
            }
        }
        nonmutating set {
            do {
                let data = try JSONEncoder().encode(newValue)
                defaults.set(data, forKey: key)
            } catch {
              
            }
        }
    }

    init(_ key: String, defaultV: T) {
        self.key = key
        self.defaultValue = defaultV
    }
}


@propertyWrapper
public struct RoundedTwoDecimal<Value: BinaryFloatingPoint> {
    private var value: Value?

    public init(wrappedValue: Value?) {
        self.wrappedValue = wrappedValue
    }

    public var wrappedValue: Value? {
        get { value }
        set {
            guard let v = newValue else {
                value = nil
                return
            }
            let rounded = (Double(v) * 100).rounded() / 100
            value = Value(rounded)
        }
    }
}
