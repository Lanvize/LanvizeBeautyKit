import XCTest
@testable import LanvizeVideoCore

/// `GLBeautyPipeline` 用它缓存尺寸相关的 GPU 资源。这些用例守的是那条链的内存行为，
/// 而不是一个通用容器的正确性——所以断言都按「振荡 / 迁移 / 内存告警」三种真实场景组织。
final class BoundedCacheTests: XCTestCase {

    private func makeCache(capacity: Int = 2) -> BoundedCache<String, Int> {
        BoundedCache(capacity: capacity)
    }

    // MARK: - LRU

    func testValueLookupMarksMostRecentlyUsed() {
        var cache = makeCache()
        cache.insert(1, forKey: "a", at: 0)
        cache.insert(2, forKey: "b", at: 1)

        // 摸一下 a，它就该排到最前，于是插入 c 时被挤掉的是 b 而不是 a。
        XCTAssertEqual(cache.value(forKey: "a", at: 2), 1)
        XCTAssertEqual(cache.insert(3, forKey: "c", at: 3), [2])
        XCTAssertNil(cache.value(forKey: "b", at: 4))
        XCTAssertEqual(cache.value(forKey: "a", at: 5), 1)
    }

    /// 溢出的值要被**交还**而不是静默丢弃：调用方拿它去做归还、flush 之类的收尾，
    /// 吞掉就等于让那份 GPU 资源只能等 ARC，而 ARC 的时机不可控。
    func testInsertReturnsEvictedValues() {
        var cache = makeCache(capacity: 1)
        XCTAssertEqual(cache.insert(1, forKey: "a", at: 0), [])
        XCTAssertEqual(cache.insert(2, forKey: "b", at: 1), [1])
        XCTAssertEqual(cache.count, 1)
    }

    func testReinsertingSameKeyReplacesRatherThanDuplicates() {
        var cache = makeCache()
        cache.insert(1, forKey: "a", at: 0)
        cache.insert(9, forKey: "a", at: 1)
        XCTAssertEqual(cache.count, 1)
        XCTAssertEqual(cache.value(forKey: "a", at: 2), 9)
    }

    // MARK: - 闲置淘汰：迁移 vs 振荡

    /// 场景迁移：旧尺寸被留在缓存里再没人摸过，超时后应被放掉。
    /// 这是「另一个场景的死内存」那 37MB 的唯一出口。
    func testMigrationLeavesStaleEntryAndItGetsEvicted() {
        var cache = makeCache()
        cache.insert(1, forKey: "音视频", at: 0)
        cache.insert(2, forKey: "美颜", at: 10)

        // 只有美颜这个尺寸在被持续使用。
        for tick in stride(from: 11, through: 40, by: 1) {
            _ = cache.value(forKey: "美颜", at: CFTimeInterval(tick))
        }

        XCTAssertEqual(cache.evictIdle(before: 40 - 30), [1])
        XCTAssertEqual(cache.count, 1)
        XCTAssertEqual(cache.value(forKey: "美颜", at: 41), 2)
    }

    /// 振荡：两个尺寸都在期限内被摸过，一个都不能淘汰。误淘汰的代价是用户
    /// 每次拿起放下手机都看见一次重建卡顿——那正是这个缓存存在的理由。
    func testOscillationKeepsBothEntries() {
        var cache = makeCache()
        cache.insert(1, forKey: "静止", at: 0)
        cache.insert(2, forKey: "运动", at: 1)

        var now: CFTimeInterval = 1
        for _ in 0..<10 {
            now += 3
            _ = cache.value(forKey: "静止", at: now)
            now += 3
            _ = cache.value(forKey: "运动", at: now)
        }

        XCTAssertEqual(cache.evictIdle(before: now - 30), [])
        XCTAssertEqual(cache.count, 2)
    }

    /// 最近使用的那一项即便超时也留着：链路还活着就至少需要当前尺寸这一份，
    /// 淘汰它只会让下一帧原地重建。整条链不用了走的是 `removeAll()`。
    func testMostRecentEntrySurvivesEvenWhenItselfIdle() {
        var cache = makeCache()
        cache.insert(1, forKey: "a", at: 0)
        cache.insert(2, forKey: "b", at: 1)

        XCTAssertEqual(cache.evictIdle(before: 1000), [1])
        XCTAssertEqual(cache.count, 1, "唯一剩下的一份不该被淘汰")
        XCTAssertEqual(cache.evictIdle(before: 1000), [])
    }

    func testEvictIdleOnEmptyOrSingleEntryIsNoOp() {
        var empty = makeCache()
        XCTAssertEqual(empty.evictIdle(before: 1000), [])

        var single = makeCache()
        single.insert(1, forKey: "a", at: 0)
        XCTAssertEqual(single.evictIdle(before: 1000), [])
        XCTAssertEqual(single.count, 1)
    }

    /// 淘汰要**逐项**判定，不能因为最旧的那项没过期就整批留下，也不能因为
    /// 有一项过期就整批扔掉。容量将来若放大，这条是唯一能挡住那类错误的断言。
    func testEvictIdleIsPerEntryNotAllOrNothing() {
        var cache = makeCache(capacity: 4)
        cache.insert(1, forKey: "a", at: 0)
        cache.insert(2, forKey: "b", at: 100)
        cache.insert(3, forKey: "c", at: 5)
        cache.insert(4, forKey: "d", at: 100)

        // 最近使用序为 d, c, b, a。截止 50：c(5) 与 a(0) 过期，b(100) 不过期。
        XCTAssertEqual(Set(cache.evictIdle(before: 50)), [1, 3])
        XCTAssertEqual(cache.count, 2)
        XCTAssertEqual(cache.value(forKey: "d", at: 200), 4)
        XCTAssertEqual(cache.value(forKey: "b", at: 200), 2)
    }

    // MARK: - 内存告警

    func testShrinkToMostRecentKeepsExactlyOneAndReturnsTheRest() {
        var cache = makeCache(capacity: 3)
        cache.insert(1, forKey: "a", at: 0)
        cache.insert(2, forKey: "b", at: 1)
        cache.insert(3, forKey: "c", at: 2)

        XCTAssertEqual(cache.shrinkToMostRecent(), [2, 1])
        XCTAssertEqual(cache.count, 1)
        XCTAssertEqual(cache.value(forKey: "c", at: 3), 3,
                       "保留的必须是最近使用的那一份，否则告警之后立刻重建")
    }

    /// 告警可能连着来。第二次应当无事发生，而不是把仅剩的那份也放掉——
    /// 那会让画面在内存压力下黑一帧，而告警本身并不保证接下来一定被杀。
    func testRepeatedShrinkIsIdempotent() {
        var cache = makeCache()
        cache.insert(1, forKey: "a", at: 0)
        cache.insert(2, forKey: "b", at: 1)

        XCTAssertEqual(cache.shrinkToMostRecent(), [1])
        XCTAssertEqual(cache.shrinkToMostRecent(), [])
        XCTAssertEqual(cache.count, 1)
    }

    // MARK: - 边界

    /// 容量 0 会让缓存永远为空，于是每帧重建一次帧池——比不缓存还糟，
    /// 因为重建发生在热路径上。构造器把它抬到 1。
    func testCapacityIsClampedToAtLeastOne() {
        var cache = makeCache(capacity: 0)
        cache.insert(1, forKey: "a", at: 0)
        XCTAssertEqual(cache.value(forKey: "a", at: 1), 1)
    }
}
