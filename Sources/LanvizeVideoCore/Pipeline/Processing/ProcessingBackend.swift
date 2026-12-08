import Metal

/// 处理链的实现后端。迁移期两者并存，用于对同一输入做视觉 A/B。
public enum ProcessingBackend: String, Hashable, CaseIterable {
    /// 基于 gpupixel 的 GLES2 实现。过渡态。
    case openGL
    /// Metal 实现。目标态。
    case metal
}

public enum ProcessingBackendError: Error, CustomStringConvertible {
    case backendUnavailable(ProcessingBackend, registered: [ProcessingBackend])

    public var description: String {
        switch self {
        case .backendUnavailable(let backend, let registered):
            let list = registered.map(\.rawValue).sorted().joined(separator: ", ")
            return """
            后端 \(backend.rawValue) 未注册。已注册：[\(list)]。\
            GL 后端住在 LanvizeGLBeauty，且**注册是显式的**：需先调 GLBeautyBackend.register()。\
            纯 Swift 没有模块加载钩子，链接进来不等于已注册（理由见该方法的注释）。
            """
        }
    }
}

/// 后端工厂。由各后端所在的 target 实现并注册。
///
/// 这条接缝的作用是让内核不必知道 GL 后端的存在：GL 实现依赖 gpupixel，
/// 而内核刻意不依赖它。注册在运行期发生，方向是从 Kit 指向内核。
public protocol FrameProcessorFactory: AnyObject {
    var backend: ProcessingBackend { get }
    func makeProcessor(context: GPUContext) throws -> FrameProcessor
}

/// 后端注册表与运行期选择开关。
///
/// 双后端并存期需要三种能力：按名字取后端（灰度开关）、同时取两个后端（视觉 diff）、
/// 以及在某后端缺席时给出可诊断的失败而非兜底到另一个——静默兜底会让 A/B 结果失去意义。
public final class FrameProcessorRegistry: @unchecked Sendable {
    public static let shared = FrameProcessorRegistry()

    private let lock = createLock()
    private var factories: [ProcessingBackend: FrameProcessorFactory] = [:]
    private var _selectedBackend: ProcessingBackend = .metal

    init() {}

    // MARK: - 注册

    public func register(_ factory: FrameProcessorFactory) {
        lock.sync { factories[factory.backend] = factory }
    }

    public var availableBackends: Set<ProcessingBackend> {
        lock.sync { Set(factories.keys) }
    }

    // MARK: - 运行期选择

    /// 当前选用的后端。可在运行期切换，用于灰度与现场排查。
    public var selectedBackend: ProcessingBackend {
        get { lock.sync { _selectedBackend } }
        set { lock.sync { _selectedBackend = newValue } }
    }

    public func makeProcessor(context: GPUContext) throws -> FrameProcessor {
        try makeProcessor(backend: selectedBackend, context: context)
    }

    /// 显式指定后端。视觉 diff 时对同一输入分别取两个后端，故不能只依赖当前选择。
    public func makeProcessor(backend: ProcessingBackend,
                              context: GPUContext) throws -> FrameProcessor {
        let factory = lock.sync { factories[backend] }
        guard let factory else {
            throw ProcessingBackendError.backendUnavailable(
                backend,
                registered: Array(availableBackends)
            )
        }
        return try factory.makeProcessor(context: context)
    }

    /// 仅供测试重置状态。
    func reset() {
        lock.sync {
            factories.removeAll()
            _selectedBackend = .metal
        }
    }
}
