import SwiftUI

struct LBSwitchView: View {
    let isOn: Bool
    let isEnabled: Bool
    let action: () -> Void

    private let disabledOpacity: Double = 0.45

    init(
        isOn: Bool,
        isEnabled: Bool = true,
        action: @escaping () -> Void
    ) {
        self.isOn = isOn
        self.isEnabled = isEnabled
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(isOn ? "lb_switch_on" : "lb_switch_off", bundle: .module)
                .resizable()
                .scaledToFit()
                .frame(width: 41, height: 25)
                .padding(8)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : disabledOpacity)
        .animation(.easeInOut(duration: 0.18), value: isOn)
    }
}

#Preview {
    VStack(spacing: 20) {
        HStack(spacing: 20) {
            LBSwitchView(isOn: false) { }
            LBSwitchView(isOn: true) { }
        }

        HStack(spacing: 20) {
            LBSwitchView(isOn: false, isEnabled: false) { }
            LBSwitchView(isOn: true, isEnabled: false) { }
        }
    }
    .padding()
    .background(Color(white: 0.2))
}
