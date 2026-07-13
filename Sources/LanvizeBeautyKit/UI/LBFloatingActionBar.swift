import SwiftUI

struct LBFloatingActionBar: View {
    let primaryTitle: String
    let quickActions: [String]
    let onPrimaryTap: () -> Void
    let onQuickTap: (String) -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onPrimaryTap) {
                HStack(spacing: 8) {
                    Image(systemName: primaryTitle == "拍照" ? "camera.fill" : "square.and.arrow.down.fill")
                        .font(.system(size: 14, weight: .semibold))
                    Text(primaryTitle)
                        .font(.system(size: 14, weight: .semibold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 16)
                .frame(height: 44)
                .background(Color.black.opacity(0.55))
                .clipShape(Capsule())
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(quickActions, id: \.self) { action in
                        Button(action) {
                            onQuickTap(action)
                        }
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .frame(height: 40)
                        .background(Color.white.opacity(0.18))
                        .clipShape(Capsule())
                    }
                }
                .padding(.trailing, 2)
            }
        }
        .padding(.horizontal, 16)
    }
}

#Preview {
    ZStack {
        Color.black.ignoresSafeArea()
        LBFloatingActionBar(
            primaryTitle: "拍照",
            quickActions: ["磨皮", "美白", "瘦脸"],
            onPrimaryTap: {},
            onQuickTap: { _ in }
        )
    }
}
