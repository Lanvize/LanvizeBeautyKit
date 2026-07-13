import SwiftUI

struct LBEditorContentContainerView: View {
    @ObservedObject var state: LBEditorState
    @ObservedObject var mediaController: LBMediaController
    @State private var captureObserver: NSObjectProtocol?
    @State private var flipObserver: NSObjectProtocol?

    var body: some View {
        ZStack(alignment: .bottom) {
            contentView
        }
        .onAppear {
            print("[ContentContainerDebug] onAppear, sourceType: \(state.sourceType)")
            if state.sourceType == .camera {
                print("[ContentContainerDebug] Setting up camera")
                setupCamera()
            } else if state.sourceType == .photo, let image = state.images.first {
                print("[ContentContainerDebug] Loading photo")
                mediaController.loadPhoto(image)
            } else if state.sourceType == .video {
                print("[ContentContainerDebug] Video source type, waiting for loadVideoForEditing...")
            }
            setupCaptureObserver()
        }
        .onDisappear {
            print("[ContentContainerDebug] onDisappear")
            mediaController.stopPreview()
            LBBeautyController.shared.clear()
            removeCaptureObserver()
        }
        .onChange(of: mediaController.capturedImage) { newImage in
            if newImage != nil {
                handleCapturedPhoto(newImage!)
            }
        }
        .onChange(of: mediaController.captureError) { error in
            if let error {
                handleCaptureError(error)
            }
        }
        .onChange(of: mediaController.isCapturing) { isCapturing in
            state.isCaptureInProgress = isCapturing
        }
        .onChange(of: state.sourceType) { newSourceType in
            print("[ContentContainerDebug] sourceType changed to: \(newSourceType)")
            if newSourceType == .camera {
                setupCamera()
            } else if newSourceType == .photo {
                mediaController.stopPhotoMode()
                mediaController.reset()
                state.isCaptureInProgress = false
                if let image = state.images.first {
                    mediaController.loadPhoto(image)
                }
            } else if newSourceType == .video {
                print("[ContentContainerDebug] Video source type onChange - waiting for loadVideoForEditing")
            }
            setupCaptureObserver()
        }
    }

    // MARK: - Content View

    @ViewBuilder
    private var contentView: some View {
        RoundedRectangle(cornerRadius: LBEditorLayout.contentCornerRadius, style: .continuous)
            .fill(
                LinearGradient(
                    colors: state.sourceType == .camera
                    ? [Color(red: 0.08, green: 0.09, blue: 0.12)]
                    : [Color(red: 0.24, green: 0.20, blue: 0.32), Color(red: 0.10, green: 0.09, blue: 0.16)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay {
                LBMediaMTKPreviewRepresentable(controller: mediaController)
                    .ignoresSafeArea()
            }
    }

    // MARK: - Actions

    private func setupCaptureObserver() {
        removeCaptureObserver()
        captureObserver = NotificationCenter.default.addObserver(
            forName: .lbEditorCaptureRequested,
            object: nil,
            queue: .main
        ) { [self] note in
            let resolution: PhotoExportResolution = {
                if let raw = note.userInfo?["resolution"] as? String,
                   let parsed = PhotoExportResolution(rawValue: raw) {
                    return parsed
                }
                return .original
            }()
            self.capturePhoto(resolution: resolution)
        }
        flipObserver = NotificationCenter.default.addObserver(
            forName: .lbEditorFlipCamera,
            object: nil,
            queue: .main
        ) { [self] _ in
            self.mediaController.switchCamera()
        }
    }

    private func setupCamera() {
        state.loadPersistedBeautyPreferences()
        state.isCaptureInProgress = mediaController.isCapturing
        setupCaptureObserver()
        mediaController.startCameraPreview()
    }

    private func removeCaptureObserver() {
        if let captureObserver {
            NotificationCenter.default.removeObserver(captureObserver)
            self.captureObserver = nil
        }
        if let flipObserver {
            NotificationCenter.default.removeObserver(flipObserver)
            self.flipObserver = nil
        }
    }

    private func capturePhoto(resolution: PhotoExportResolution) {
//        guard state.sourceType == .camera else { return }
        mediaController.capturePhoto(resolution: resolution)
        state.isCaptureInProgress = mediaController.isCapturing
    }

    private func handleCapturedPhoto(_ image: UIImage) {
        mediaController.reset()
        state.isCaptureInProgress = false
    }

    private func handleCaptureError(_ error: String) {
        mediaController.reset()
        state.isCaptureInProgress = false
    }
}

#Preview {
    ZStack {
        Color.black.ignoresSafeArea()
        let previewMediaController = LBMediaController()
        LBEditorContentContainerView(state: LBEditorState(sourceType: .camera, showsIntensitySlider: true), mediaController: previewMediaController)
            .padding()
    }
}
