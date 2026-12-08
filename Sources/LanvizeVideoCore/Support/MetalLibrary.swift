import Metal

/// 加载本模块编译出的 `default.metallib`。
///
/// SwiftPM 会把 target 内的 `.metal` 源编译并链接进 `Bundle.module` 的
/// `default.metallib`，因此走 `makeDefaultLibrary(bundle:)` 而非运行期编译源码字符串：
/// 后者把 shader 的语法错误从构建期推到了运行期。
enum MetalLibrary {
    static func load(device: MTLDevice) throws -> MTLLibrary {
        guard let library = try? device.makeDefaultLibrary(bundle: Bundle.module) else {
            throw ColorConversionError.metalLibraryUnavailable
        }
        return library
    }

    static func makeComputePipeline(device: MTLDevice,
                                    functionName: String) throws -> MTLComputePipelineState {
        let library = try load(device: device)
        guard let function = library.makeFunction(name: functionName) else {
            throw ColorConversionError.kernelNotFound(functionName)
        }
        return try device.makeComputePipelineState(function: function)
    }

    /// 覆盖整张目标纹理的线程网格配置。
    static func dispatch(_ encoder: MTLComputeCommandEncoder,
                         pipeline: MTLComputePipelineState,
                         width: Int,
                         height: Int) {
        let threadWidth = pipeline.threadExecutionWidth
        let threadHeight = max(1, pipeline.maxTotalThreadsPerThreadgroup / threadWidth)
        encoder.dispatchThreads(
            MTLSize(width: width, height: height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: threadWidth, height: threadHeight, depth: 1)
        )
    }
}
