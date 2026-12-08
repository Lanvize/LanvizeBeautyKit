import CoreVideo
import Metal

/// 把任意来源的帧归一为处理链的工作格式 BGRA（design.md D11）。
///
/// 已是 BGRA 的帧**原样返回入参**，不分配、不转换、不触碰 GPU——相机若以 BGRA 采集，
/// 这条路径一分钱不付。
public final class InputNormalizer {

    public let width: Int
    public let height: Int

    private let context: GPUContext
    private let lock = createLock()
    private var converter: YCbCrToBGRAConverter?
    private var outputPool: FramePool?
    /// I420 平面上传用的暂存池，按 fourcc 分别持有：同一路来源不会同时是 full 与 video range。
    private var stagingPools: [VideoPixelFormat: FramePool] = [:]
    private var _passthroughCount = 0
    private var _convertedCount = 0

    public init(context: GPUContext, width: Int, height: Int) {
        self.context = context
        self.width = width
        self.height = height
    }

    // MARK: - CVPixelBuffer 来源

    /// - Returns: BGRA 帧；输出池触达硬上限时返回 `nil`（丢帧）。
    public func normalize(_ frame: VideoFrame,
                          into commandBuffer: MTLCommandBuffer) throws -> VideoFrame? {
        if frame.format == .bgra {
            lock.sync { _passthroughCount += 1 }
            return frame
        }

        let converter = try resolveConverter()
        guard let output = try resolveOutputPool().acquire(metadata: frame.metadata,
                                                          readiness: frame.readiness)
        else {
            return nil
        }
        try converter.encode(into: commandBuffer, input: frame, output: output)
        lock.sync { _convertedCount += 1 }
        return output
    }

    // MARK: - I420 平面来源

    /// 把 CPU 平面数据归一为 BGRA 帧。
    ///
    /// 平面数据来自网络或解码器的 CPU 内存，那一次逐行拷贝无法避免；能避免的是
    /// **格式换算**——YCbCr→RGB 的算术全部在 GPU 上，CPU 只做线性搬运。
    public func normalize(_ source: I420PlaneSource,
                          into commandBuffer: MTLCommandBuffer) throws -> VideoFrame? {
        try source.validate()
        guard source.width == width, source.height == height else {
            throw FrameProcessorError.dimensionMismatch(
                input: (source.width, source.height),
                output: (width, height)
            )
        }

        let converter = try resolveConverter()
        let staging = try resolveStagingPool(format: source.pixelFormat)
        guard let stagingFrame = try staging.acquire(metadata: source.metadata) else {
            return nil
        }
        try Self.upload(source, into: stagingFrame.pixelBuffer)

        guard let output = try resolveOutputPool().acquire(metadata: source.metadata) else {
            return nil
        }
        try converter.encode(into: commandBuffer, input: stagingFrame, output: output)
        lock.sync { _convertedCount += 1 }
        return output
    }

    /// 逐平面、逐行拷贝，尊重两侧各自的 stride。
    ///
    /// 不能整块 memcpy：CoreVideo 为对齐挑的 `bytesPerRow` 与来源的 stride 通常不同，
    /// 按来源 stride 整块拷会逐行错位，表现为画面斜向撕裂。
    private static func upload(_ source: I420PlaneSource,
                               into pixelBuffer: CVPixelBuffer) throws {
        guard CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess else {
            throw ColorConversionError.planeSourceInvalid(reason: "暂存缓冲加锁失败")
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        let planes: [(source: UnsafeRawPointer, stride: Int, width: Int, height: Int)] = [
            (source.luma, source.lumaStride, source.width, source.height),
            (source.chromaBlue, source.chromaBlueStride, source.width / 2, source.height / 2),
            (source.chromaRed, source.chromaRedStride, source.width / 2, source.height / 2),
        ]

        for (index, plane) in planes.enumerated() {
            guard let destination = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, index) else {
                throw ColorConversionError.planeSourceInvalid(reason: "平面 \(index) 基址为空")
            }
            let destinationStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, index)
            for row in 0..<plane.height {
                memcpy(destination.advanced(by: row * destinationStride),
                       plane.source.advanced(by: row * plane.stride),
                       plane.width)
            }
        }
    }

    // MARK: - 惰性资源

    private func resolveConverter() throws -> YCbCrToBGRAConverter {
        if let converter = lock.sync({ self.converter }) { return converter }
        let created = try YCbCrToBGRAConverter(context: context)
        return lock.sync {
            if let existing = self.converter { return existing }
            self.converter = created
            return created
        }
    }

    private func resolveOutputPool() throws -> FramePool {
        if let pool = lock.sync({ self.outputPool }) { return pool }
        let created = try makePool(format: .bgra, name: "input-normalizer-output")
        return lock.sync {
            if let existing = self.outputPool { return existing }
            self.outputPool = created
            return created
        }
    }

    private func resolveStagingPool(format: VideoPixelFormat) throws -> FramePool {
        if let pool = lock.sync({ self.stagingPools[format] }) { return pool }
        let created = try makePool(format: format, name: "input-normalizer-staging")
        return lock.sync {
            if let existing = self.stagingPools[format] { return existing }
            self.stagingPools[format] = created
            return created
        }
    }

    private func makePool(format: VideoPixelFormat, name: String) throws -> FramePool {
        // 入口的帧只在归一化期间在途，不被下游长期持有，故按 1 帧声明。
        let budget = FramePoolBudget(
            format: format,
            width: width,
            height: height,
            sinkDeclarations: [SinkFrameDeclaration(name: name, maximumHeldFrames: 1)]
        )
        return try FramePool(context: context,
                             format: format,
                             width: width,
                             height: height,
                             budget: budget)
    }

    // MARK: - 观测

    public var passthroughCount: Int { lock.sync { _passthroughCount } }
    public var convertedCount: Int { lock.sync { _convertedCount } }
    /// 是否已因转换需求分配过资源。BGRA 采集下应始终为 `false`。
    public var hasAllocatedConversionResources: Bool { lock.sync { converter != nil } }

    /// 本归一化器持有的帧池占用。
    ///
    /// BGRA 采集下恒为零——池是惰性构造的，而 BGRA 帧走的是原样返回那条早退，
    /// 一块都不会分配。所以这个数非零本身就说明「入口确实在转格式」。
    public var framePoolFootprint: FramePoolFootprint {
        lock.sync {
            var total = outputPool?.footprint ?? .zero
            for pool in stagingPools.values {
                total = total + pool.footprint
            }
            return total
        }
    }
}
