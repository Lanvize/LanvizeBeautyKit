internal import gpupixel

extension RoomStickerFilter {
    /// 一次调用完成「设路径 + 开启」。
    ///
    /// 分两句写时，两句之间存在一个 `value` 已更新而 `enable` 仍为 false 的窗口；
    /// 贴纸几何的建立由 filter 内部在这两个写入上驱动，窗口内到达的帧会看到半个状态。
    /// 顺序固定为先 `value` 后 `enable`，与既有调用点一致。
    func apply(path: String) {
        value = .path(path: path)
        enable = true
    }
}
