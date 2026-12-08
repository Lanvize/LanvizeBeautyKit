import QuartzCore

/// 定容 LRU，附闲置淘汰。
///
/// ## 它为什么不只是一个 LRU
///
/// 用它缓存的是尺寸相关的 GPU 资源（帧池、归一化器、出口适配器）。这类资源重建一次
/// 是 6 块 IOSurface 的同步分配，1080p 下约 48MB，发生在用户拿起手机那一刻——
/// 正是最不该卡的时候。所以要缓存。
///
/// 但「该留第二份吗」这个问题，在两种访问形态下答案相反：
///
/// ```
/// 振荡  静止 ⇄ 运动，运动自适应分辨率让两个尺寸真的来回切
///       → 该留。扔了就是每次拿起放下都重建一次
///
/// 迁移  音视频场景 → 美颜场景，旧尺寸不会再回来
///       → 该扔。攥着的是另一个场景的死内存，一整套 720p 约 37MB、1080p 约 85MB
/// ```
///
/// 纯 LRU 分不出这两者——两种形态下缓存里都是「两个尺寸各一份」。区分它们的只有时间：
/// 振荡的两个尺寸持续都在被摸，迁移走掉的那个从此无人问津。因此在容量之外加一道
/// 闲置期限，由调用方周期性调用 `evictIdle(before:)` 收割。
///
/// ## 为什么用数组
///
/// 容量是个位数，线性扫描比哈希便宜；而且顺序本身就是 LRU 需要的状态，
/// 用字典还得再维护一份顺序。
public struct BoundedCache<Key: Hashable, Value> {

    private struct Entry {
        let key: Key
        let value: Value
        var usedAt: CFTimeInterval
    }

    private let capacity: Int
    /// 最近使用的在前。
    private var entries: [Entry] = []

    public init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    /// 当前缓存的全部值，顺序为最近使用在前。
    public var values: [Value] { entries.map(\.value) }

    public var count: Int { entries.count }

    /// 取值并标记为最近使用。
    public mutating func value(forKey key: Key, at now: CFTimeInterval) -> Value? {
        guard let index = entries.firstIndex(where: { $0.key == key }) else { return nil }
        var entry = entries.remove(at: index)
        entry.usedAt = now
        entries.insert(entry, at: 0)
        return entry.value
    }

    @discardableResult
    public mutating func insert(_ value: Value,
                                forKey key: Key,
                                at now: CFTimeInterval) -> [Value] {
        entries.removeAll { $0.key == key }
        entries.insert(Entry(key: key, value: value, usedAt: now), at: 0)
        guard entries.count > capacity else { return [] }
        let overflow = entries.count - capacity
        let dropped = entries.suffix(overflow).map(\.value)
        entries.removeLast(overflow)
        return dropped
    }

    /// 淘汰闲置超时的项，返回被淘汰的值。
    ///
    /// 最近使用的那一项永不淘汰，哪怕它也超时了：链路还活着就至少需要当前尺寸这一份，
    /// 淘汰它只会让下一帧原地重建，而下一帧恰恰证明了它没有真的闲置。
    /// 要连它一起放掉是 `removeAll()` 的语义，那属于「这条链不用了」。
    @discardableResult
    public mutating func evictIdle(before deadline: CFTimeInterval) -> [Value] {
        guard entries.count > 1 else { return [] }
        var evicted: [Value] = []
        // 倒序遍历，索引 0 不参与。倒序是为了让删除不影响尚未检查的下标。
        for index in stride(from: entries.count - 1, through: 1, by: -1)
        where entries[index].usedAt < deadline {
            evicted.append(entries.remove(at: index).value)
        }
        return evicted
    }

    /// 只保留最近使用的一项，返回被放掉的值。内存告警时用。
    @discardableResult
    public mutating func shrinkToMostRecent() -> [Value] {
        guard entries.count > 1 else { return [] }
        let dropped = entries[1...].map(\.value)
        entries.removeSubrange(1...)
        return dropped
    }

    public mutating func removeAll() {
        entries.removeAll()
    }
}
