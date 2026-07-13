import Foundation
import AVFoundation
import Vision
import VisionKit
import CoreImage.CIFilterBuiltins

#if !os(macOS)
enum BackImgType {
    case blur
    case mask(CIImage?)
}

private enum InstanceState {
    case unknown
    case hasInstance
    case none
}

final class RoomVirtualBackground {
    private var _maskRequest: Any? = nil

    @available(iOS 17.0, *)
    private var maskRequest: VNGeneratePersonInstanceMaskRequest? {
        if let req = _maskRequest as? VNGeneratePersonInstanceMaskRequest {
            return req
        }
        let req = VNGeneratePersonInstanceMaskRequest()
        _maskRequest = req
        return req
    }

    private var _segRequest: Any? = nil
    @available(iOS 15.0, *)
    private var segRequest: VNGeneratePersonSegmentationRequest? {
        if let req = _segRequest as? VNGeneratePersonSegmentationRequest {
            return req
        }
        let req = VNGeneratePersonSegmentationRequest()
        _segRequest = req
        return req
    }

    private lazy var ciContext = CIContext()
    private var resiseImg: CIImage?
    private var frameCounter: UInt64 = 0
    @Locked private var outputPool: CVPixelBufferPool?
    @Locked private var lastBuffer: CVPixelBuffer?
    private var lastBufferSize: CGSize?

    private let visionQueue = DispatchQueue(label: "com.app.virtualbg.vision")
    @Locked private var isProcessing = false

    private var state: InstanceState = .unknown
    private var noInstanceFrameCount: Int = 0
    private let noInstanceThreshold = 10
    private let noInstancRecheckInterval = 15
    private var lastVisionFrameIndex: UInt64 = 0

    var resiseOritation: CGImagePropertyOrientation?

    var backType: BackImgType = .blur {
        didSet {
            clear()
        }
    }

    typealias ForegroundMaskCompletion = (CVPixelBuffer?) -> Void

    init() {
        setup()
    }

    func clear() {
        if let pool = outputPool {
            CVPixelBufferPoolFlush(pool, .excessBuffers)
        }
        outputPool = nil
        lastBuffer = nil
        resiseImg = nil
    }

    deinit {
        clear()
        ciContext.clearCaches()
        _maskRequest = nil
        _segRequest = nil
    }
}

extension RoomVirtualBackground {
    func setForegroundMask(from pixelBuffer: CVPixelBuffer, completion: ForegroundMaskCompletion?) {
        let shouldStart = $isProcessing.withLock { flag -> Bool in
            if flag { return false }
            flag = true
            return true
        }
        guard shouldStart else {
            deliverCachedOrOriginal(pixelBuffer, completion: completion)
            return
        }

        visionQueue.async { [weak self] in
            self?.setForegroundMaskWith(from: pixelBuffer, completion: completion)
        }
    }
}

private extension RoomVirtualBackground {
    func setup() {
        if #available(iOS 17.0, *) {
            maskRequest?.preferBackgroundProcessing = true
            maskRequest?.revision = VNGeneratePersonInstanceMaskRequestRevision1
        } else if #available(iOS 15.0, *) {
            segRequest?.preferBackgroundProcessing = true
            segRequest?.qualityLevel = .fast
        }
    }

    func setForegroundMaskWith(from pixelBuffer: CVPixelBuffer, completion: ForegroundMaskCompletion?) {
        autoreleasepool {
            defer { isProcessing = false }
            updateBufferSizeIfNeeded(pixelBuffer)
            frameCounter += 1

            if #available(iOS 17.0, *) {
                setMaskRequest(from: pixelBuffer, completion: completion)
            } else if #available(iOS 15.0, *) {
                setSegRequest(from: pixelBuffer, completion: completion)
            }
        }
    }

    func deliverCachedOrOriginal(_ pixelBuffer: CVPixelBuffer, completion: ForegroundMaskCompletion?) {
        if let surface = lastBuffer {
            completion?(surface)
            return
        }
        completion?(pixelBuffer)
    }

    func render(_ img: CIImage, _ buffer: CVPixelBuffer, completion: ForegroundMaskCompletion?) {
        autoreleasepool {
            guard let b = createOutputBuffer(matching: buffer), let completion else {
                return
            }
            ciContext.render(img, to: b)
            lastBuffer = b
            completion(b)
        }
    }

    func createOutputBuffer(matching input: CVPixelBuffer) -> CVPixelBuffer? {
        if outputPool == nil {
            let attrs: [String: Any] = [
                kCVPixelBufferWidthKey as String: CVPixelBufferGetWidth(input),
                kCVPixelBufferHeightKey as String: CVPixelBufferGetHeight(input),
                kCVPixelBufferPixelFormatTypeKey as String: CVPixelBufferGetPixelFormatType(input),
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                kCVPixelBufferMetalCompatibilityKey as String: false
            ]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &outputPool)
        }
        guard let outputPool else {
            return nil
        }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, outputPool, &out)
        return out
    }

    func updateBufferSizeIfNeeded(_ pixelBuffer: CVPixelBuffer) {
        let size = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        if lastBufferSize != size {
            lastBufferSize = size
            clear()
        }
    }
}

private extension RoomVirtualBackground {
    @available(iOS 17.0, *)
    func setMaskRequest(from pixelBuffer: CVPixelBuffer, completion: ForegroundMaskCompletion?) {
        guard let maskRequest else {
            completion?(pixelBuffer)
            return
        }

        if state == .none {
            let framesSinceLastVision = frameCounter &- lastVisionFrameIndex
            if framesSinceLastVision < noInstancRecheckInterval {
                handleNoInstanceState(pixelBuffer, completion: completion)
                return
            }
        }
        lastVisionFrameIndex = frameCounter

        let visionContext = makeVisionInput(from: pixelBuffer,
                                            maxSide: 1080,
                                            avoidUpscale: true)

        let handler = VNImageRequestHandler(
            ciImage: visionContext.visionImage,
            orientation: .up
        )

        do {
            try handler.perform([maskRequest])

            guard let observation = maskRequest.results?.first else {
                handleNoInstanceState(pixelBuffer, completion: completion)
                return
            }

            let allInstances = observation.allInstances
            guard !allInstances.isEmpty else {
                handleNoInstanceState(pixelBuffer, completion: completion)
                return
            }

            state = .hasInstance
            noInstanceFrameCount = 0

            let lowResPix = try observation.generateMaskedImage(
                ofInstances: allInstances,
                from: handler,
                croppedToInstancesExtent: false
            )

            switch backType {
            case .blur:
                setblurImg(origin: visionContext.visionImage, pixelBuffer: lowResPix, completion: completion)
            case .mask(let back):
                setMaskImg(backImg: back, pixelBuffer: lowResPix, completion: completion)
            }
        } catch {
            handleNoInstanceState(pixelBuffer, completion: completion)
        }
    }

    func setblurImg(origin: CVPixelBuffer?, pixelBuffer: CVPixelBuffer, completion: ForegroundMaskCompletion?) {
        if let origin {
            let img = CIImage(cvPixelBuffer: pixelBuffer)
                .composited(over: CIImage(cvPixelBuffer: origin)
                    .clampedToExtent()
                    .applyingFilter("CIGaussianBlur", parameters: ["inputRadius": 30]))
            render(img, pixelBuffer, completion: completion)
        } else {
            let img = CIImage(cvPixelBuffer: pixelBuffer)
                .clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: ["inputRadius": 15])
            render(img, pixelBuffer, completion: completion)
        }
    }

    func setblurImg(origin: CIImage, pixelBuffer: CVPixelBuffer, completion: ForegroundMaskCompletion?) {
        let img = CIImage(cvPixelBuffer: pixelBuffer)
            .composited(over: origin
                .clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: ["inputRadius": 30]))
        render(img, pixelBuffer, completion: completion)
    }

    func setMaskImg(backImg: CIImage?,
                    pixelBuffer: CVPixelBuffer,
                    completion: ForegroundMaskCompletion?,
                    origin: Bool = false) {
        guard let backImg else {
            completion?(pixelBuffer)
            return
        }
      
        let targetSize = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        if resiseImg == nil {
            if let resiseOritation {
                resiseImg = backImg.oriented(resiseOritation).aspectFill(to: targetSize)
            } else {
                resiseImg = backImg.aspectFill(to: targetSize)
            }
        }
        guard let resiseImg else {
            completion?(pixelBuffer)
            return
        }
      
        if origin {
            render(resiseImg, pixelBuffer, completion: completion)
        } else {
            let img = CIImage(cvPixelBuffer: pixelBuffer)
                .composited(over: resiseImg)
            render(img, pixelBuffer, completion: completion)
        }
    }
}

private extension RoomVirtualBackground {
    @available(iOS 15.0, *)
    func setSegRequest(from pixelBuffer: CVPixelBuffer, completion: ForegroundMaskCompletion?) {
        guard let segRequest else {
            completion?(pixelBuffer)
            return
        }
        let handle = VNSequenceRequestHandler()
        do {
            try handle.perform([segRequest], on: pixelBuffer)
            guard let pix = segRequest.results?.first?.pixelBuffer else {
                handleNoInstanceState(pixelBuffer, completion: completion)
                return
            }

            switch backType {
            case .blur:
                blurWithMask(original: pixelBuffer, mask: pix, completion: completion)
            case .mask(let back):
                blend(backImg: back, original: pixelBuffer, mask: pix, completion: completion)
            }
        } catch {
            handleNoInstanceState(pixelBuffer, completion: completion)
        }
    }

    func blend(backImg: CIImage?,
               original framePixelBuffer: CVPixelBuffer,
               mask maskPixelBuffer: CVPixelBuffer,
               completion: ForegroundMaskCompletion?) {
        guard let backImg else {
            completion?(framePixelBuffer)
            return
        }
        let targetSize = CGSize(width: CVPixelBufferGetWidth(framePixelBuffer), height: CVPixelBufferGetHeight(framePixelBuffer))
        let originalImage = CIImage(cvPixelBuffer: framePixelBuffer)
        var maskImage = CIImage(cvPixelBuffer: maskPixelBuffer)

        let scaleX = originalImage.extent.width / maskImage.extent.width
        let scaleY = originalImage.extent.height / maskImage.extent.height
        maskImage = maskImage.transformed(by: .init(scaleX: scaleX, y: scaleY))

        if resiseImg == nil {
            if let resiseOritation {
                resiseImg = backImg.oriented(resiseOritation).aspectFill(to: targetSize)
            } else {
                resiseImg = backImg.aspectFill(to: targetSize)
            }
        }
        let blendFilter = CIFilter.blendWithRedMask()
        blendFilter.inputImage = originalImage
        blendFilter.backgroundImage = resiseImg
        blendFilter.maskImage = maskImage

        guard let out = blendFilter.outputImage else {
            return
        }
        render(out, framePixelBuffer, completion: completion)
    }

    func blurWithMask(original framePixelBuffer: CVPixelBuffer,
                      mask maskPixelBuffer: CVPixelBuffer,
                      completion: ForegroundMaskCompletion?) {
        let originalImage = CIImage(cvPixelBuffer: framePixelBuffer)
        var maskImage = CIImage(cvPixelBuffer: maskPixelBuffer)

        let scaleX = originalImage.extent.width / maskImage.extent.width
        let scaleY = originalImage.extent.height / maskImage.extent.height
        maskImage = maskImage.transformed(by: .init(scaleX: scaleX, y: scaleY))

        let blurredBackground = originalImage
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: ["inputRadius": 30])

        let blendFilter = CIFilter.blendWithRedMask()
        blendFilter.inputImage = originalImage
        blendFilter.backgroundImage = blurredBackground
        blendFilter.maskImage = maskImage

        guard let out = blendFilter.outputImage else {
            completion?(framePixelBuffer)
            return
        }

        render(out, framePixelBuffer, completion: completion)
    }
}

private extension RoomVirtualBackground {
    func handleNoInstanceState(_ pixelBuffer: CVPixelBuffer, completion: ForegroundMaskCompletion?) {
        noInstanceFrameCount += 1

        if noInstanceFrameCount >= noInstanceThreshold {
            state = .none
        }
        handleNoInstance(pixelBuffer, completion: completion)
    }

    private func handleNoInstance(_ pixelBuffer: CVPixelBuffer, completion: ForegroundMaskCompletion?) {
        switch backType {
        case .blur:
            setblurImg(origin: nil, pixelBuffer: pixelBuffer, completion: completion)
        case .mask(let backImg):
            setMaskImg(backImg: backImg, pixelBuffer: pixelBuffer, completion: completion, origin: true)
        }
    }
}

private struct VisionInputContext {
    let originalImage: CIImage
    let visionImage: CIImage
    let scale: CGFloat
}

private extension RoomVirtualBackground {
    func makeVisionInput(from pixelBuffer: CVPixelBuffer,
                         maxSide: CGFloat = 720,
                         avoidUpscale: Bool = true) -> VisionInputContext {
        let originalCI = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = originalCI.extent
        let w = extent.width
        let h = extent.height

        let currentMax = max(w, h)

        var scale = maxSide / currentMax
        if avoidUpscale {
            scale = min(scale, 1.0)
        }

        let visionCI: CIImage
        if scale == 1.0 {
            visionCI = originalCI
        } else {
            visionCI = originalCI.transformed(by: .init(scaleX: scale, y: scale))
        }

        return VisionInputContext(
            originalImage: originalCI,
            visionImage: visionCI,
            scale: scale
        )
    }
}

extension CIImage {
    func aspectFill(to targetSize: CGSize) -> CIImage {
        let originalSize = extent.size
        guard originalSize.width > 0, originalSize.height > 0 else {
            return self
        }
        let scale = max(targetSize.width / originalSize.width,
                        targetSize.height / originalSize.height)
        let scaledImage = transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let scaledExtent = scaledImage.extent

        let cropOrigin = CGPoint(x: (scaledExtent.width - targetSize.width) / 2,
                                y: (scaledExtent.height - targetSize.height) / 2)
        let cropRect = CGRect(origin: cropOrigin, size: targetSize)
        let cropped = scaledImage.cropped(to: cropRect)
        let aligned = cropped.transformed(by: CGAffineTransform(translationX: -cropRect.origin.x,
                                                                y: -cropRect.origin.y))
        return aligned
    }
}

#endif
