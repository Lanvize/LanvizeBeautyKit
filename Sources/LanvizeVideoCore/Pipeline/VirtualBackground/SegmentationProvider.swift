import CoreMedia
import CoreVideo
import Metal

/// 前景分割 mask：单通道 `.r8Unorm` 纹理，1 为前景、0 为背景。
///
/// 直接持有纹理而非 `CIImage`，是为了让 mask 能作为 `texture` 参数进合成 kernel。
/// 原实现把 mask 包成 `CIImage` 再交给 `CIFilter.blendWithRedMask()`，那条路径上
/// mask 与帧的每一次组合都要过一遍 CoreImage 的图求解与中间纹理分配。
///
/// mask 分辨率通常低于帧分辨率（Vision 会降采样），这里刻意不做尺寸对齐：
/// 合成 kernel 以归一化坐标采样，由采样器做双线性放大。原实现用
/// `maskImage.transformed(by: scaleX/scaleY)` 显式缩放，多产出一张中间图。
public struct SegmentationMask {

    /// 这张 mask 是**为哪一帧**算出来的。
    ///
    /// 必须携带，否则无从判断 mask 有多旧。见 `VirtualBackgroundFeature.maximumMaskAge`。
    public let timestamp: CMTime

    private let planeTexture: PlaneTexture

    public var texture: MTLTexture { planeTexture.texture }
    public var width: Int { planeTexture.width }
    public var height: Int { planeTexture.height }

    init(timestamp: CMTime, planeTexture: PlaneTexture) {
        self.timestamp = timestamp
        self.planeTexture = planeTexture
    }
}

/// 分割的当前结论。
///
/// 「无可用 mask」与「确认无人」必须分开，它们要求完全相反的行为：
///
/// - `pending` 时透传原帧。分割还没跑出结果，此时对整帧施加背景效果会在启动的头几帧
///   闪一下全屏模糊。
/// - `absent` 时对**整帧**施加背景效果。用户开了「模糊背景」而画面里没有人，
///   这时给出清晰的房间画面是隐私问题——判定无人恰恰是最该模糊的情形。
///
/// 早先把两者都表达为 `nil`，于是二者只能取同一种行为，必然有一个是错的。
public enum SegmentationState {
    /// 尚无结果：分割在途，或刚启动还没跑过。
    case pending
    /// 分割完成且检出前景。
    case foreground(SegmentationMask)
    /// 分割完成且确认画面中无前景。
    case absent
}

/// 人像分割的来源。
///
/// 抽成契约有两个具体收益，而非只为「解耦」：
///
/// 其一，分割是虚拟背景里唯一可能被替换的部分——Vision 之外还有自训练模型、
/// 第三方 SDK、以及测试用的固定 mask。把它做成注入点，合成 pass 就不必为此改动。
///
/// 其二，它把「分割是异步的」这件事固定在接口形状里。`submit` 与 `latestMask` 分离，
/// 意味着调用方无法写出「等分割完成再合成」的代码——那正是原实现在运动场景下
/// 画面冻结的根因（见 `VirtualBackgroundFeature` 对回退语义的说明）。
public protocol SegmentationProvider: AnyObject {

    /// 提交一帧用于分割。**必须立即返回**，分割在实现自己的队列上进行。
    ///
    /// 实现应自行做在途去重：分割慢于帧率时，新提交应被丢弃而非排队，
    /// 否则队列会无界增长，且算出来的都是过期结果。
    func submit(_ frame: VideoFrame)

    /// 取当前结论。见 `SegmentationState` 对三种取值各自要求的行为。
    func currentState() -> SegmentationState

    /// 丢弃内部状态与缓存。分辨率切换或功能关闭时调用。
    func reset()
}

extension GPUContext {

    /// 把单通道 mask 缓冲绑成纹理。
    ///
    /// 与 `makeFrame` 同理走 `GPUContext`：纹理缓存必须与 device 同寿，
    /// 「没有 GPU 上下文就造不出可采样对象」这条不变量对 mask 同样成立。
    public func makeMask(pixelBuffer: CVPixelBuffer,
                         timestamp: CMTime) throws -> SegmentationMask {
        let binding = try maskBinder.bindMask(pixelBuffer: pixelBuffer)
        return SegmentationMask(timestamp: timestamp,
                                planeTexture: PlaneTexture(binding: binding))
    }
}
