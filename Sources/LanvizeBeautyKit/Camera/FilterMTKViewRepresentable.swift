import SwiftUI
internal import MetalKit

/// SwiftUI representable wrapper for FilterMTKView.
/// Used to embed FilterMTKView in SwiftUI views for photo mode rendering.
struct FilterMTKViewRepresentable: UIViewRepresentable {
    weak var mtkView: FilterMTKView?
    
    func makeUIView(context: Context) -> FilterMTKView {
        return mtkView ?? FilterMTKView()
    }
    
    func updateUIView(_ uiView: FilterMTKView, context: Context) {
    }
}
