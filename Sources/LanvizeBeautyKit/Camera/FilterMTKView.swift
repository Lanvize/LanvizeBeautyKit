import UIKit
internal import MetalKit
import CoreVideo
import simd

// MARK: - Vertex Data Structures
private struct Vertex {
    var position: SIMD4<Float>
    var texCoord: SIMD2<Float>
}

enum BufferFormatType {
    case nv12
    case bgra
}

// MARK: - FilterMTKView
final class FilterMTKView: MTKView {
    
    // MARK: - Metal Core Components
    private var commandQueue: MTLCommandQueue!
    private var pipelineStateNV12: MTLRenderPipelineState!
    private var pipelineStateBGRA: MTLRenderPipelineState!
    private var textureCache: CVMetalTextureCache!
    private var vertexBuffer: MTLBuffer!
    private var samplerState: MTLSamplerState!
    
    // MARK: - Frame Texture Resource
    private let textureLock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer?
    private var activeFormat: BufferFormatType = .nv12
    private var yTexture: MTLTexture?
    private var uvTexture: MTLTexture?
    private var bgraTexture: MTLTexture?
    // 修复：格式+尺寸二元缓存，避免不同格式同宽高跳过刷新
    private var lastTexInfo: (format: BufferFormatType, size: SIMD2<Int>) = (.nv12, .zero)
    
    // MARK: - View Layout State
    private var isMirrored: Bool = true
    private var viewportSize: SIMD2<Float> = .zero
    
    enum FillMode {
        case aspectFit
        case aspectFill
    }
    
    var fillMode: FillMode = .aspectFill {
        didSet { resetTexInfoAndUpdateVertex() }
    }
    
    // MARK: - Init
    override init(frame: CGRect, device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        super.init(frame: frame, device: device ?? MTLCreateSystemDefaultDevice())
        commonInit()
    }
    
    required init(coder: NSCoder) {
        super.init(coder: coder)
        self.device = MTLCreateSystemDefaultDevice()
        commonInit()
    }
    
    private func commonInit() {
        guard let device = self.device else {
            fatalError("Metal device unavailable")
        }
        
        self.colorPixelFormat = .bgra8Unorm
        self.framebufferOnly = false
        self.isPaused = false
        self.enableSetNeedsDisplay = false
        self.preferredFramesPerSecond = 60
        self.delegate = self
        
        setupMetal(device: device)
    }
    
    private func setupMetal(device: MTLDevice) {
        commandQueue = device.makeCommandQueue()
        
        guard createTextureCache(device: device),
              createAllPipelineStates(device: device),
              createVertexBuffer(device: device),
              createSamplerState(device: device) else {
            fatalError("Metal initialize failed")
        }
    }
    
    private func createTextureCache(device: MTLDevice) -> Bool {
        var cache: CVMetalTextureCache?
        let result = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        guard result == kCVReturnSuccess, let textureCache = cache else { return false }
        self.textureCache = textureCache
        return true
    }
    
    private func createAllPipelineStates(device: MTLDevice) -> Bool {
        guard let library = makeDualFormatShaderLibrary(device: device) else { return false }
        
        guard let vertNV12 = library.makeFunction(name: "vertexShader"),
              let fragNV12 = library.makeFunction(name: "fragmentShaderNV12") else {
            return false
        }
        let pipeNV12Desc = MTLRenderPipelineDescriptor()
        pipeNV12Desc.vertexFunction = vertNV12
        pipeNV12Desc.fragmentFunction = fragNV12
        pipeNV12Desc.colorAttachments[0].pixelFormat = colorPixelFormat
        
        guard let fragBGRA = library.makeFunction(name: "fragmentShaderBGRA") else { return false }
        let pipeBGRADesc = MTLRenderPipelineDescriptor()
        pipeBGRADesc.vertexFunction = vertNV12
        pipeBGRADesc.fragmentFunction = fragBGRA
        pipeBGRADesc.colorAttachments[0].pixelFormat = colorPixelFormat
        
        do {
            pipelineStateNV12 = try device.makeRenderPipelineState(descriptor: pipeNV12Desc)
            pipelineStateBGRA = try device.makeRenderPipelineState(descriptor: pipeBGRADesc)
            return true
        } catch {
            print("Pipeline create error: \(error)")
            return false
        }
    }
    
    private func makeDualFormatShaderLibrary(device: MTLDevice) -> MTLLibrary? {
        let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct VertexIn {
            float4 position [[attribute(0)]];
            float2 texCoord [[attribute(1)]];
        };

        struct VertexOut {
            float4 position [[position]];
            float2 texCoord;
        };

        vertex VertexOut vertexShader(uint vertexID [[vertex_id]],
                                      constant VertexIn *vertices [[buffer(0)]]) {
            VertexOut out;
            out.position = vertices[vertexID].position;
            out.texCoord = vertices[vertexID].texCoord;
            return out;
        }

        fragment float4 fragmentShaderNV12(
            VertexOut in [[stage_in]],
            texture2d<float> textureY [[texture(0)]],
            texture2d<float> textureUV [[texture(1)]],
            sampler textureSampler [[sampler(0)]]
        ) {
            float yRaw = textureY.sample(textureSampler, in.texCoord).r;
            float y = (yRaw - 16.0 / 255.0) * (255.0 / 219.0);

            float2 uvRaw = textureUV.sample(textureSampler, in.texCoord).rg;
            float u = (uvRaw.x - 128.0 / 255.0) * (255.0 / 224.0);
            float v = (uvRaw.y - 128.0 / 255.0) * (255.0 / 224.0);

            float r = y + 1.402 * v;
            float g = y - 0.34414 * u - 0.71414 * v;
            float b = y + 1.772 * u;

            float3 rgb = clamp(float3(r, g, b), 0.0, 1.0);
            return float4(rgb, 1.0);
        }

        fragment float4 fragmentShaderBGRA(
            VertexOut in [[stage_in]],
            texture2d<float> textureBGRA [[texture(0)]],
            sampler textureSampler [[sampler(0)]]
        ) {
            return textureBGRA.sample(textureSampler, in.texCoord);
        }
        """
        do {
            return try device.makeLibrary(source: shaderSource, options: nil)
        } catch {
            print("Shader compile error: \(error)")
            return nil
        }
    }
    
    private func createVertexBuffer(device: MTLDevice) -> Bool {
        vertexBuffer = device.makeBuffer(length: MemoryLayout<Vertex>.stride * 4, options: .storageModeShared)
        return vertexBuffer != nil
    }
    
    private func createSamplerState(device: MTLDevice) -> Bool {
        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge
        samplerState = device.makeSamplerState(descriptor: samplerDescriptor)
        return samplerState != nil
    }
    
    // MARK: Public API
    func updateFrame(with pixelBuffer: CVPixelBuffer) {
        textureLock.lock()
        // 修复1：切换格式时强制清空所有旧纹理，防止缓存残留错乱
        clearAllTexturesInternal()
        
        latestPixelBuffer = pixelBuffer
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        switch pixelFormat {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            activeFormat = .nv12
        case kCVPixelFormatType_32BGRA:
            activeFormat = .bgra
        default:
            textureLock.unlock()
            return
        }
        // 修复2：切换格式直接重置尺寸标记，强制刷新顶点
        resetTexInfoAndUpdateVertex()
        textureLock.unlock()
    }
    
    func setMirrored(_ mirrored: Bool) {
        isMirrored = mirrored
        resetTexInfoAndUpdateVertex()
    }
    
    // MARK: Internal Texture Clear Helper
    private func clearAllTexturesInternal() {
        yTexture = nil
        uvTexture = nil
        bgraTexture = nil
    }
    
    // 修复3：统一重置缓存标记入口
    private func resetTexInfoAndUpdateVertex() {
        lastTexInfo = (activeFormat, .zero)
        updateVertexBuffer()
    }
    
    // MARK: Private Texture Create
    private func createNV12Textures(_ pixelBuffer: CVPixelBuffer) {
        clearAllTexturesInternal()
        
        // 每次创建前清空缓存，确保返回新的 texture（不受旧 pixelBuffer 影响）
        CVMetalTextureCacheFlush(textureCache, 0)
        
        let yWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let yHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        var cvYTexture: CVMetalTexture?
        let yStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, pixelBuffer, nil,
            .r8Unorm, yWidth, yHeight, 0, &cvYTexture
        )
        
        let uvWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
        let uvHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
        var cvUVTexture: CVMetalTexture?
        let uvStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, pixelBuffer, nil,
            .rg8Unorm, uvWidth, uvHeight, 1, &cvUVTexture
        )
        
        guard yStatus == kCVReturnSuccess, uvStatus == kCVReturnSuccess,
              let validY = cvYTexture, let validUV = cvUVTexture else {
            clearAllTexturesInternal()
            return
        }
        yTexture = CVMetalTextureGetTexture(validY)
        uvTexture = CVMetalTextureGetTexture(validUV)
    }
    
    private func createBGRATexture(_ pixelBuffer: CVPixelBuffer) {
        clearAllTexturesInternal()
        
        // 每次创建前清空缓存，确保返回新的 texture（不受旧 pixelBuffer 影响）
        CVMetalTextureCacheFlush(textureCache, 0)
        
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        var cvBGRATex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, pixelBuffer, nil,
            .bgra8Unorm, width, height, 0, &cvBGRATex
        )
        guard status == kCVReturnSuccess, let cvTex = cvBGRATex else {
            clearAllTexturesInternal()
            return
        }
        bgraTexture = CVMetalTextureGetTexture(cvTex)
    }
    
    private func updateVertexBuffer() {
        var texW: Float = 0
        var texH: Float = 0
        
        switch activeFormat {
        case .nv12:
            guard let tex = yTexture else { return }
            texW = Float(tex.width)
            texH = Float(tex.height)
        case .bgra:
            guard let tex = bgraTexture else { return }
            texW = Float(tex.width)
            texH = Float(tex.height)
        }
        
        let currentSize = SIMD2(Int(texW), Int(texH))
        let currentInfo = (activeFormat, currentSize)
        // 修复4：格式不一样就算尺寸相同也要刷新顶点
        guard currentInfo != lastTexInfo else { return }
        lastTexInfo = currentInfo
        
        let viewW = viewportSize.x
        let viewH = viewportSize.y
        guard viewW > 0, viewH > 0, texW > 0, texH > 0 else { return }
        
        let texAspect = texW / texH
        let viewAspect = viewW / viewH
        
        var scaleX: Float = 1.0
        var scaleY: Float = 1.0
        
        switch fillMode {
        case .aspectFit:
            if texAspect > viewAspect {
                scaleY = viewAspect / texAspect
            } else {
                scaleX = texAspect / viewAspect
            }
        case .aspectFill:
            if texAspect > viewAspect {
                scaleX = texAspect / viewAspect
            } else {
                scaleY = viewAspect / texAspect
            }
        }
        
        let flipX: Float = isMirrored ? -1.0 : 1.0
        let vertices: [Vertex] = [
            Vertex(position: SIMD4(-scaleX * flipX, -scaleY, 0, 1), texCoord: SIMD2(0, 1)),
            Vertex(position: SIMD4( scaleX * flipX, -scaleY, 0, 1), texCoord: SIMD2(1, 1)),
            Vertex(position: SIMD4(-scaleX * flipX,  scaleY, 0, 1), texCoord: SIMD2(0, 0)),
            Vertex(position: SIMD4( scaleX * flipX,  scaleY, 0, 1), texCoord: SIMD2(1, 0))
        ]
        memcpy(vertexBuffer.contents(), vertices, MemoryLayout<Vertex>.stride * 4)
    }
}

// MARK: - MTKViewDelegate
extension FilterMTKView: MTKViewDelegate {
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        viewportSize = SIMD2(Float(size.width), Float(size.height))
        resetTexInfoAndUpdateVertex()
    }
    
    func draw(in view: MTKView) {
        // 防御：view 已暂停时直接返回（防止 cleanup 竞争）
        if isPaused {
            return
        }
        // 防御：commandQueue 已被 cleanup 时返回
        guard let cq = commandQueue,
              let drawable = currentDrawable,
              let renderPassDescriptor = currentRenderPassDescriptor,
              let commandBuffer = cq.makeCommandBuffer() else {
            return
        }
        
        
        textureLock.lock()
        if let pixelBuffer = latestPixelBuffer {
            switch activeFormat {
            case .nv12:
                createNV12Textures(pixelBuffer)
            case .bgra:
                createBGRATexture(pixelBuffer)
            }
        }
      
        textureLock.unlock()
        
        var ready = false
        switch activeFormat {
        case .nv12:
            ready = (yTexture != nil && uvTexture != nil)
        case .bgra:
            ready = (bgraTexture != nil)
        }
        guard ready else { return }
        
        updateVertexBuffer()
        
        renderPassDescriptor.colorAttachments[0].loadAction = .clear
        renderPassDescriptor.colorAttachments[0].storeAction = .store
        renderPassDescriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else { return }
        
        switch activeFormat {
        case .nv12:
            encoder.setRenderPipelineState(pipelineStateNV12)
            encoder.setFragmentTexture(yTexture, index: 0)
            encoder.setFragmentTexture(uvTexture, index: 1)
        case .bgra:
            encoder.setRenderPipelineState(pipelineStateBGRA)
            encoder.setFragmentTexture(bgraTexture, index: 0)
        }
        
        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
        encoder.setFragmentSamplerState(samplerState, index: 0)
        
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

// MARK: - Resource Cleanup
extension FilterMTKView {
    /// Lightweight cleanup for state transitions.
    /// Clears frame data but preserves core Metal resources for reuse.
    /// Use this when switching between media modes to ensure clean state.
    func forceCleanup() {
        // Pause display link immediately to prevent draw calls during cleanup
        isPaused = true
        
        textureLock.lock()
        latestPixelBuffer = nil
        clearAllTexturesInternal()
        lastTexInfo = (.nv12, .zero)
        textureLock.unlock()
        
        // Flush texture cache to release cached textures
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
    }
    
    /// Resume rendering after cleanup.
    /// Call this when reuse the view after forceCleanup() or cleanup().
    func resume() {
        print("[FilterMTKView] resume() called, isPaused was: \(isPaused)")
        isPaused = false
        print("[FilterMTKView] resume() completed, isPaused now: \(isPaused), commandQueue: \(commandQueue != nil)")
    }
    
    /// Full cleanup for complete deallocation.
    /// Destroys all Metal resources including commandQueue and textureCache.
    func cleanup() {
        // Pause display link immediately to prevent draw calls during cleanup
        isPaused = true
        
        textureLock.lock()
        latestPixelBuffer = nil
        clearAllTexturesInternal()
        lastTexInfo = (.nv12, .zero)
        textureLock.unlock()
        
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
        
        pipelineStateNV12 = nil
        pipelineStateBGRA = nil
        samplerState = nil
        vertexBuffer = nil
        commandQueue = nil
        textureCache = nil
    }
}
