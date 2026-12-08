import Foundation
import LanvizeVideoCore
import gpupixel

/// 把 GL 后端接进 `FrameProcessorRegistry`，让「按后端名取处理器」这件事对 GL 也成立。
///
/// 在此之前注册表里只有 Metal 后端与测试用的 stub，`ProcessingBackend.openGL` 是个
/// 取不到实现的枚举值。后果不是报错——`makeProcessor(backend: .openGL)` 会抛
/// `backendUnavailable`，那条错误信息还写着「GL 后端由 LanvizeBeautyKit 在初始化时注册」，
/// 而那句话从来没有对应的代码。也就是说注册表的双后端能力（灰度开关、视觉 diff）
/// 一直只有一半。
///
/// ## 为什么注册是显式的
///
/// 纯 Swift 没有模块加载钩子（`+load` / `__attribute__((constructor))` 那类东西对
/// Swift target 不适用），所以「链接了就自动注册」做不到，除非在某个 API 的第一次调用里
/// 顺手注册——那会让注册时机取决于宿主先调了哪个方法，A/B 时最难查的一类问题。
///
/// 故要求调用方显式调 `register()`。代价是可能忘记调，但忘记的表现是
/// `backendUnavailable` 直接抛出并列出已注册后端，一眼能看出问题；
/// 而隐式注册忘记的表现是静默拿到另一个后端的结果。
public enum GLBeautyBackend {

    /// 把 GL 后端登记进 `registry`。重复调用无副作用（后一次覆盖同一个键）。
    ///
    /// 离线 A/B（`OfflineReplayDriver.compareBackends`）与需要运行期切后端的宿主调它。
    /// 实时链路不需要——`GLBeautyPipeline` 直接构造 `GLBeautyProcessor`，不经注册表。
    public static func register(in registry: FrameProcessorRegistry = .shared) {
        registry.register(Factory())
    }

    /// - Note: 工厂只拿得到 `GPUContext`，拿不到 `FiterHandle`，所以它用进程单例
    ///   `FilterEngine.engine.filterHandle`。这与 `GLBeautyProcessor.init` 刻意要求
    ///   显式传入句柄的理由相冲突（让「用了哪个单例」出现在调用点），但注册表的签名
    ///   是内核定的、且内核不认识 `FiterHandle`。取单例这件事因此收在这一个地方，
    ///   而不是让 `makeProcessor` 多一个内核无从填写的参数。
    private final class Factory: FrameProcessorFactory {
        let backend: ProcessingBackend = .openGL

        /// - Throws: `GLBeautyProcessorError.callbackSlotAlreadyBound`，当进程内已有
        ///   `GLBeautyProcessor` 存活。`FiterHandle.handleBuffer` 是**进程内唯一**的输出
        ///   回调槽，故经注册表取 GL 后端与实时链路（`GLBeautyPipeline`）互斥：
        ///   要做离线 A/B 就不能同时有活的预览。这不是本类的限制，是 gpupixel 当前 API
        ///   的形状；写在这里是为了让它在失败时可归因，而不是显示成「后端坏了」。
        func makeProcessor(context: GPUContext) throws -> FrameProcessor {
            try GLBeautyProcessor(context: context,
                                  handle: FilterEngine.engine.filterHandle)
        }
    }
}
