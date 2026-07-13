import SwiftUI

struct LBHoldToDisableButton: View {
    let onHoldBegin: () -> Void
    let onHoldEnd: () -> Void
    @State private var isPressed = false

    var body: some View {
        HStack(spacing: 6) {
          Image("lb_contrast", bundle: .module)
        }
        .foregroundColor(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .scaleEffect(isPressed ? 0.96 : 1.0)
        .animation(.easeInOut(duration: 0.15), value: isPressed)
        .onLongPressGesture(
            minimumDuration: 0,
            pressing: { pressing in
                if pressing && !isPressed {
                    isPressed = true
                    onHoldBegin()
                } else if !pressing && isPressed {
                    isPressed = false
                    onHoldEnd()
                }
            },
            perform: {}
        )
    }
}

#Preview {
    ZStack {
        Color.black.ignoresSafeArea()
        LBHoldToDisableButton(
            onHoldBegin: { print("Hold begin") },
            onHoldEnd: { print("Hold end") }
        )
    }
}
