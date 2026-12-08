import Foundation
import Combine
internal import gpupixel

/// 滤镜与贴纸的资源目录（显示层数据源隔离）。
///
/// Filter 与 Sticker 各自持有一个独立的 `MaterialRepository` 实例，二者不共享
/// 任何可变状态（列表、下载态、下载进度、磁盘目录均相互独立），从根本上消除
/// 切换 Tab 时的资源串台。
///
/// 隔离不变式（务必遵守，破坏任一条都会导致串台/落错目录）：
///   ① `filterRepo` 只处理 `.filter`；`stickerRepo` 只处理 `.paster`，绝不交叉调用。
///   ② 滤镜/贴纸链路只经由本类访问资源，不再直接读 `FilterEngine.engine.materialRepository`。
///   ③ 应用一律按本地路径（滤镜 `style.value = .path` / 贴纸 `stiker.value = .path`），
///      不使用 `RoomStyleEffectFilter.applyStyle(id:)`（其内部会刷新单例 repo，破坏 ②）。
@MainActor
final class MaterialCatalog: ObservableObject {

    static let shared = MaterialCatalog()

    /// 仅处理 `.filter` 类别（不变式 ①）
    let filterRepo: MaterialRepository?
    /// 仅处理 `.paster` 类别（不变式 ①）
    let stickerRepo: MaterialRepository?

    private var cancellables = Set<AnyCancellable>()

    private init() {
        filterRepo = try? MaterialRepository()
        stickerRepo = try? MaterialRepository()
        setupObservation()
    }

    /// 将两个 repo 的变更合并转发为自身 `objectWillChange`，供 UI 刷新。
    private func setupObservation() {
        filterRepo?.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshFilterKeyIndex()
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        stickerRepo?.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshStickerKeyIndex()
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
    }

    // MARK: - id → key 索引（鉴权用）
    //
    // SDK 的滤镜/贴纸鉴权按语义 `key`（如 "Aramis"）判定，而 App 领域标识用素材 `id`
    // （UUID 十六进制）。本类是素材（同时持有 id 与 key）的唯一权威持有者，因此把
    // id→key 的镜像也放在这里，作为鉴权解析的单一数据源，避免另建游离注册表。
    //
    // 用 `nonisolated(unsafe)` 暴露：鉴权入口 `BeautyAuthorizationService.evaluate` 被显式
    // 设计为 `nonisolated`（可从任意上下文调用，如面板 mapper），需要能在不 hop 主 actor
    // 的前提下读取。索引只在主线程写入（素材列表更新走 `receive(on: .main)`），主线程读取，
    // 满足 nonisolated(unsafe) 的使用约束。
    nonisolated(unsafe) private static var filterKeyById: [String: String] = [:]
    nonisolated(unsafe) private static var stickerKeyById: [String: String] = [:]

    /// 解析滤镜素材 id 对应的语义 key。未加载/查不到返回 nil（调用方按需拦截）。
    nonisolated static func filterKey(forId id: String) -> String? {
        filterKeyById[id]
    }

    /// 解析贴纸素材 id 对应的语义 key。未加载/查不到返回 nil（调用方按需拦截）。
    nonisolated static func stickerKey(forId id: String) -> String? {
        stickerKeyById[id]
    }

    private func refreshFilterKeyIndex() {
        Self.filterKeyById = Dictionary(
            (filterRepo?.materials ?? []).map { ($0.id, $0.key) },
            uniquingKeysWith: { _, latest in latest }
        )
    }

    private func refreshStickerKeyIndex() {
        Self.stickerKeyById = Dictionary(
            (stickerRepo?.materials ?? []).map { ($0.id, $0.key) },
            uniquingKeysWith: { _, latest in latest }
        )
    }

    // MARK: - 列表

    /// 滤镜列表（`filterRepo` 已按类别隔离，直接返回全部，不再按 type 二次过滤）
    var filterMaterials: [CachedBeautyMaterial] {
        filterRepo?.materials ?? []
    }

    /// 贴纸列表
    var stickerMaterials: [CachedBeautyMaterial] {
        stickerRepo?.materials ?? []
    }

    // MARK: - 下载态 / 本地路径

    func filterState(for id: String) -> UnifiedStickerState {
        filterRepo?.unifiedState(for: id) ?? .notDownloaded
    }

    func stickerState(for id: String) -> UnifiedStickerState {
        stickerRepo?.unifiedState(for: id) ?? .notDownloaded
    }

    func filterLocalPath(for id: String) -> String? {
        if case .downloaded(let path) = filterRepo?.unifiedState(for: id) { return path }
        return nil
    }

    func stickerLocalPath(for id: String) -> String? {
        if case .downloaded(let path) = stickerRepo?.unifiedState(for: id) { return path }
        return nil
    }

    // MARK: - 刷新（不变式 ①：各刷各的类别）

    func refreshFilters() async {
        await filterRepo?.refresh(category: .filter)
        refreshFilterKeyIndex()
    }

    func refreshStickers() async {
        await stickerRepo?.refresh(category: .paster)
        refreshStickerKeyIndex()
    }

    /// 并行预取两个类别，最小化冷启动切 Tab 的空窗。
    func preloadAll() async {
        async let filters: Void = refreshFilters()
        async let stickers: Void = refreshStickers()
        _ = await (filters, stickers)
    }

    // MARK: - 下载（不变式 ①：各下各的 repo）

    func downloadFilter(id: String) async throws -> String {
        guard let repo = filterRepo else {
            throw NSError(domain: "MaterialCatalog", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "filterRepo unavailable"])
        }
        print("[DLDBG][Catalog] repo.download(filter) CALL id=\(id) stateBefore=\(repo.unifiedState(for: id).map(String.init(describing:)) ?? "nil")")
        do {
            let path = try await repo.download(id: id)
            print("[DLDBG][Catalog] repo.download(filter) RET id=\(id) path=\(path) stateAfter=\(repo.unifiedState(for: id).map(String.init(describing:)) ?? "nil")")
            return path
        } catch {
            print("[DLDBG][Catalog] repo.download(filter) THREW id=\(id) error=\(error) stateAfter=\(repo.unifiedState(for: id).map(String.init(describing:)) ?? "nil")")
            throw error
        }
    }

    func downloadSticker(id: String) async throws -> String {
        guard let repo = stickerRepo else {
            throw NSError(domain: "MaterialCatalog", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "stickerRepo unavailable"])
        }
        print("[DLDBG][Catalog] repo.download(sticker) CALL id=\(id) stateBefore=\(repo.unifiedState(for: id).map(String.init(describing:)) ?? "nil")")
        do {
            let path = try await repo.download(id: id)
            print("[DLDBG][Catalog] repo.download(sticker) RET id=\(id) path=\(path) stateAfter=\(repo.unifiedState(for: id).map(String.init(describing:)) ?? "nil")")
            return path
        } catch {
            print("[DLDBG][Catalog] repo.download(sticker) THREW id=\(id) error=\(error) stateAfter=\(repo.unifiedState(for: id).map(String.init(describing:)) ?? "nil")")
            throw error
        }
    }
}
