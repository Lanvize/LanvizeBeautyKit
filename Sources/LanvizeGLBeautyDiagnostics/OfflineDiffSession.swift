import CoreVideo
import Foundation
import LanvizeGLBeauty
import LanvizeVideoCore
import LanvizeVideoHarness
import Metal
import gpupixel

public enum OfflineDiffError: Error, CustomStringConvertible {
    case livePipelineActive

    public var description: String {
        switch self {
        case .livePipelineActive:
            return """
            进程内已有活的 GLBeautyProcessor（多半是实时预览的 GLBeautyPipeline）。\
            FiterHandle 的输出回调槽是进程内唯一的，离线 diff 必须独占它。\
            先调 GLBeautyPipeline.teardown()（或退出预览页）再跑。
            """
        }
    }
}

/// 在真机上跑一轮离线 diff 并把报告落到磁盘。任务 1.6 的宿主侧入口。
///
/// ## 为什么这不是一个单元测试
///
/// `LanvizeGLBeauty` 依赖 gpupixel 的 xcframework，而那个包只有 `ios-arm64` 一个切片，
/// 没有模拟器切片——没有任何测试 target 能 import 它。所以「GL 链改造前后逐像素一致」
/// 这类断言在 CI 上跑不到，只能在真机上跑一次、把结果写出来、人工归档。
///
/// 报告落盘而非打日志：日志会被后续输出刷掉，且热力图不是文本。默认写进
/// `Documents/offline-diff/`，Xcode 的 Devices 窗口或「文件」App 都能取出整个目录。
///
/// ## 为什么本类单独一个 target
///
/// 它要同时用到 `LanvizeGLBeauty`（gpupixel，仅真机）与 `LanvizeVideoHarness`
/// （PSNR/SSIM/PNG 编码）。让 `LanvizeGLBeauty` 直接依赖 Harness 会把这些诊断代码
/// 塞进每个出货宿主——而那个 target 单独拆出来的初衷正是「宿主只链自己要的东西」。
/// 故本 target 由需要跑验收的宿主按需引入。
///
/// ## 与实时链路互斥，这是硬约束
///
/// `FiterHandle.handleBuffer` 是进程内**唯一**的输出回调槽，`GLBeautyProcessor`
/// 用类型级标志挡住第二个实例。所以跑本会话之前必须拆掉活的 `GLBeautyPipeline`。
/// 构造期就会因此抛错（而不是跑到一半失败），错误信息直接指出该怎么做。
///
/// ## 只有一个 processor 实例，这不是省事而是正确
///
/// 入口对照的两条臂共用同一个 `GLBeautyProcessor`。既绕开了单槽位限制，也让
/// 「差异只可能来自入口路径」成为构造上的事实。
public final class OfflineDiffSession {

    private let context: GPUContext
    private let glProcessor: GLBeautyProcessor

    /// - Parameter handle: GL 链句柄。显式传入而非内部取 `FilterEngine.engine.filterHandle`，
    ///   与 `GLBeautyProcessor.init` 同一理由：让「用了哪个单例」出现在调用点。
    /// - Throws: `OfflineDiffError.livePipelineActive`，当进程内已有 `GLBeautyProcessor`。
    public init(context: GPUContext, handle: FiterHandle) throws {
        self.context = context
        do {
            self.glProcessor = try GLBeautyProcessor(context: context, handle: handle)
        } catch GLBeautyProcessorError.callbackSlotAlreadyBound {
            throw OfflineDiffError.livePipelineActive
        }
    }

    /// 取进程单例句柄。跑之前会 `GLBeautyPipeline.teardown()`，与实时预览互斥。
    public convenience init() throws {
        GLBeautyPipeline.shared.teardown()
        LegacyBufferBeauty.shared.unbind()
        try self.init(context: try GPUContext(),
                      handle: FilterEngine.engine.filterHandle)
    }

    /// 7.6 的验收：BGRA 入口 **lock + 上传** vs **零拷贝绑纹理**，逐像素一致。
    ///
    /// ```
    ///   同一段 BGRA 素材
    ///     ├─ 改造前入口：lock + glTexImage2D 上传 ─▶ 同一条 GL 链 ─▶ handleBuffer
    ///     └─ 改造后入口：CVOpenGLESTextureCache 绑定 ─▶ 同一条 GL 链 ─▶ handleBuffer
    /// ```
    ///
    /// **不是 `.buffer` vs `.texture`。** `.buffer` 出口是 SDK 回读后的 NV12（ARGBToI420
    /// + I420ToNV12），色度 4:2:0 子采样本身就有损，拿它跟纹理链路的 BGRA 做逐像素
    /// 比较，失败的是格式往返而不是零拷贝。7.6 的口径是「本组不改算法」，变量只能是
    /// 出入口绑定方式，出口必须同为调用方提供的 BGRA 帧。
    ///
    /// 两条臂包的是**同一个** `GLBeautyProcessor` 实例，只在 encode 前拨
    /// `bindsInputAsTexture`。差异只可能来自入口。
    @discardableResult
    public func runZeroCopyInputDiff(width: Int = 1280,
                                     height: Int = 720,
                                     frameCount: Int = 12,
                                     pattern: SyntheticPattern = .checkerboard(cellSize: 8),
                                     colorSpace: VideoColorSpace = .init(matrix: .bt601),
                                     directory: URL? = nil,
                                     notes: String? = nil) throws -> DiffReport {
        let source = try SyntheticFrameSource(width: width,
                                              height: height,
                                              frameCount: frameCount,
                                              pattern: pattern)
        let driver = try OfflineReplayDriver(context: context, width: width, height: height)
        let comparison = try driver.compare(
            baseline: ComparisonArm(name: "入口上传（7.1 之前，process）",
                                    source: source,
                                    processor: DeterministicGLBeautyProcessor(
                                        processor: glProcessor,
                                        bindsInputAsTexture: false),
                                    colorSpace: colorSpace),
            candidate: ComparisonArm(name: "入口零拷贝（7.1，processAsTexture）",
                                     source: source,
                                     processor: DeterministicGLBeautyProcessor(
                                        processor: glProcessor,
                                        bindsInputAsTexture: true),
                                     colorSpace: colorSpace)
        )

        return try DiffReportWriter().write(
            comparison,
            to: directory ?? Self.defaultDirectory(),
            label: "7.6-zero-copy-input",
            notes: Self.composeZeroCopyNotes(notes,
                                             width: width,
                                             height: height,
                                             pattern: pattern)
        )
    }

    /// `Documents/offline-diff/`。Xcode 的 Devices 窗口可整目录导出。
    public static func defaultDirectory() -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory,
                                                 in: .userDomainMask)[0]
        return documents.appendingPathComponent("offline-diff")
    }

    private static func composeZeroCopyNotes(_ caller: String?,
                                             width: Int,
                                             height: Int,
                                             pattern: SyntheticPattern) -> String {
        var lines: [String] = []
        if let caller, !caller.isEmpty { lines.append(caller) }
        lines.append("素材      合成 \(width)×\(height) \(describe(pattern))")
        lines.append("入口      同一段 BGRA；基线 lock+上传，候选零拷贝绑纹理")
        lines.append("出口      两侧都从 handleBuffer 拷进调用方的 BGRA")
        lines.append("关键点    SDK 在 processAsTexture 里同步检测")
        lines.append("不是      VideoPipeline.mode 的 .buffer vs .texture：那条路出口格式不同，")
        lines.append("          比出来的是色度子采样，不是零拷贝")
        return lines.joined(separator: "\n")
    }

    private static func describe(_ pattern: SyntheticPattern) -> String {
        switch pattern {
        case .gradient:
            return "渐变（全色域，对色彩换算敏感）"
        case .checkerboard(let size):
            return "棋盘格 \(size)px（高频边缘，对 stride / 半像素偏移敏感）"
        case .solid:
            return "纯色"
        }
    }
}
