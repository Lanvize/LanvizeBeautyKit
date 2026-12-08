import SwiftUI

/// SwiftUI representable for unified media preview (camera + photo).
/// Uses the shared `MetalPreviewView` from FilterMTKViewManager to prevent duplicate creation.
struct LBMediaMTKPreviewRepresentable: UIViewRepresentable {
  @ObservedObject var controller: LBMediaController
  
  func makeCoordinator() -> Coordinator {
    Coordinator()
  }
  
  func makeUIView(context: Context) -> LBMediaContainerView {
      let container = LBMediaContainerView()
      
      // 隐藏原生相机预览源（纯 AVFoundation，替代 QuickVO LocalPreviewView）
      let previewView = LBCameraSource()
      previewView.isHidden = true
      previewView.videoContentMode = .scaleAspectFill
      container.addSubview(previewView)
      controller.attachToPreview(previewView)
      
      let mtkView = FilterMTKViewManager.shared.getOrReuseView()
      mtkView.fillMode = .aspectFill
      mtkView.isUserInteractionEnabled = false
      container.addSubview(mtkView)
      controller.attachFilterMTKView(mtkView)

      previewView.translatesAutoresizingMaskIntoConstraints = false
      mtkView.translatesAutoresizingMaskIntoConstraints = false
      NSLayoutConstraint.activate([
          previewView.topAnchor.constraint(equalTo: container.topAnchor),
          previewView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
          previewView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
          previewView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
          mtkView.topAnchor.constraint(equalTo: container.topAnchor),
          mtkView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
          mtkView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
          mtkView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
      ])
      
      return container
  }
  
  func updateUIView(_ uiView: LBMediaContainerView, context: Context) {
    // No-op: view reuse strategy, no rebuild needed on update
  }
  
  /// Dismantle is no-op because we use view reuse strategy.
  /// The FilterMTKView is managed by FilterMTKViewManager singleton.
  static func dismantleUIView(_ uiView: LBMediaContainerView, coordinator: Coordinator) {
    // Do not destroy the MTKView - let FilterMTKViewManager reuse it
  }
  
  class Coordinator {
    // Coordinator for managing view lifecycle if needed in the future
  }
}

/// Container view for media preview components.
class LBMediaContainerView: UIView {}
