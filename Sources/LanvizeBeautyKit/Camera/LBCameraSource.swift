import UIKit
import AVFoundation
import CoreVideo
import gpupixel

/// 帧回调协议。替代 QuickVO `LocalPreviewViewDelegate`，使编辑器采集链路对 QuickVO/WebRTC 零依赖。
/// `rotation` 仅为签名对齐（相机基线恒为 `.rotation0`，旋转在预览层几何处理）。
protocol LBCameraSourceDelegate: AnyObject {
    func getCaputureBuffer(buffer: CVPixelBuffer, rotation: FilterVideoRotation)
}

/// 纯 AVFoundation 相机采集源（编辑器专用）。
///
/// 只负责采集，不渲染——作为隐藏子视图挂在预览容器上，帧经 delegate 交给
/// `LBMediaController` → `FilterEngine.engine.filterHandle` → `FilterPreviewView`。
/// 采集配置对齐 QuickVO `RoomCameraCapturer`（NV12 全范围、竖屏朝向、前置不镜像），
/// 保证预览与既有音视频侧观感一致、且下游格式受支持。
final class LBCameraSource: UIView {

    weak var delegate: LBCameraSourceDelegate?

    /// 与 `LocalPreviewView` API 对齐（本视图隐藏、不渲染，仅存储）。
    var videoContentMode: UIView.ContentMode = .scaleAspectFill

    let session = AVCaptureSession()
    private let videoOutput = AVCaptureVideoDataOutput()
    private var videoInput: AVCaptureDeviceInput?
    private let captureQueue = DispatchQueue(label: "com.lanvize.beauty.camera.queue")

    private var _currentPosition: AVCaptureDevice.Position = .front

    // MARK: - Init

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupSession()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupSession()
    }

    convenience init() {
        self.init(frame: .zero)
    }

    // MARK: - Control

    func start() {
        requestAccessIfNeeded { [weak self] granted in
            guard granted else { return }
            self?.captureQueue.async { [weak self] in
                guard let self, !self.session.isRunning else { return }
                self.session.startRunning()
            }
        }
    }

    func stop() {
        captureQueue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            self.session.stopRunning()
        }
    }

    func switchCamera() {
        captureQueue.async { [weak self] in
            guard let self else { return }
            self._currentPosition = (self._currentPosition == .front) ? .back : .front
            self.reconfigureSession()
        }
    }

    // MARK: - Private

    private func requestAccessIfNeeded(_ completion: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            completion(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        default:
            completion(false)
        }
    }

    private func setupSession() {
        session.beginConfiguration()

        if session.canSetSessionPreset(.high) {
            session.sessionPreset = .high
        }

        if let device = cameraDevice(position: _currentPosition) {
            do {
                let input = try AVCaptureDeviceInput(device: device)
                if session.canAddInput(input) {
                    session.addInput(input)
                    videoInput = input
                }
            } catch {
                print("[LBCameraSource] create input error: \(error)")
            }
        }

        videoOutput.alwaysDiscardsLateVideoFrames = true
        // 美颜内核 `RTCBeautyFilter.processVideoFrame` 无条件按 BGRA 单平面读取输入
        // （`CVPixelBufferGetBaseAddress` + `GPUPIXEL_FRAME_TYPE_BGRA`）。采集必须交付 BGRA；
        // 交 NV12（双平面）会读到 base=NULL/stride=0 → 对角条纹花屏。与照片模式
        // （`createPixelBuffer` 亦用 BGRA）保持同一输入契约。
        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String:
                kCVPixelFormatType_32BGRA
        ]
        videoOutput.setSampleBufferDelegate(self, queue: captureQueue)
        if session.canAddOutput(videoOutput) {
            session.addOutput(videoOutput)
        }

        updateConnectionOrientationAndMirror()
        session.commitConfiguration()
    }

    private func reconfigureSession() {
        session.beginConfiguration()

        if let oldInput = videoInput {
            session.removeInput(oldInput)
            videoInput = nil
        }

        if let device = cameraDevice(position: _currentPosition) {
            do {
                let input = try AVCaptureDeviceInput(device: device)
                if session.canAddInput(input) {
                    session.addInput(input)
                    videoInput = input
                }
            } catch {
                print("[LBCameraSource] reconfigure input error: \(error)")
            }
        }

        updateConnectionOrientationAndMirror()
        session.commitConfiguration()
    }

    private func updateConnectionOrientationAndMirror() {
        guard let connection = videoOutput.connection(with: .video) else { return }
        if connection.isVideoOrientationSupported {
            connection.videoOrientation = .portrait
        }
        // 前置不做几何镜像（与 QuickVO LocalPreviewView 交付「未镜像真实视图」一致）。
        if connection.isVideoMirroringSupported {
            connection.isVideoMirrored = false
        }
    }

    private func cameraDevice(position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .builtInDualCamera, .builtInTripleCamera],
            mediaType: .video,
            position: position
        ).devices.first
    }
}

extension LBCameraSource: AVCaptureVideoDataOutputSampleBufferDelegate {

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        delegate?.getCaputureBuffer(buffer: pixelBuffer, rotation: .rotation0)
    }
}
