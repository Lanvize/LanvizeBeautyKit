import SwiftUI

// MARK: - Custom Vertical Alignment

extension VerticalAlignment {
    private struct SliderTrackAlignmentID: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat {
            context[VerticalAlignment.center]
        }
    }
    static let sliderTrack = VerticalAlignment(SliderTrackAlignmentID.self)
}

// MARK: - Custom Horizontal Alignment

extension HorizontalAlignment {
    // 预留扩展
}

// MARK: - LBCustomSlider

struct LBCustomSlider: View {
    @Binding var value: Float
    let displayValue: String
    let onValueChanged: (Float) -> Void

    @State private var labelSize: CGSize = .zero

    private let thumbSize: CGFloat = 10
    private let trackHeight: CGFloat = 4
    private let labelVerticalPadding: CGFloat = 4

    var body: some View {
        GeometryReader { geometry in
            let trackWidth = geometry.size.width

            VStack(alignment: .leading, spacing: 6) {
                // Following label - centered above thumb
                Text(displayValue)
                    .font(.custom("Manrope-SemiBold", size: 12))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, labelVerticalPadding)
                    .background(
                        Capsule()
                            .fill(Color.black.opacity(0.5))
                    )
                    .offset(x: labelOffsetX(for: trackWidth))
                    .fixedSize()
                    .background(
                        GeometryReader { labelGeo in
                            Color.clear.preference(
                                key: LabelSizeKey.self,
                                value: labelGeo.size
                            )
                        }
                    )

                // Track with thumb
                ZStack(alignment: .leading) {
                    Color.clear
                        .frame(width: 1)
                        .alignmentGuide(.sliderTrack) { d in
                            (d.height - trackHeight) / 2
                        }
                    // Track background
                    Capsule()
                        .fill(Color.white.opacity(0.3))
                        .frame(height: trackHeight)

                    // Filled track
                    Capsule()
                        .fill(Color.white)
                        .frame(width: max(0, trackWidth * CGFloat(value)), height: trackHeight)

                    // Thumb
                    Circle()
                        .fill(Color.white)
                        .frame(width: thumbSize, height: thumbSize)
                        .shadow(color: .black.opacity(0.2), radius: 4, x: 0, y: 2)
                        .offset(x: thumbOffsetX(for: trackWidth))
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { gesture in
                                    handleDrag(location: gesture.location.x, trackWidth: trackWidth)
                                }
                        )
                }
            }
            .onPreferenceChange(LabelSizeKey.self) { size in
                labelSize = size
            }
        }
    }

    private func thumbOffsetX(for trackWidth: CGFloat) -> CGFloat {
        trackWidth * CGFloat(value) - thumbSize / 2
    }

    private func labelOffsetX(for trackWidth: CGFloat) -> CGFloat {
        let halfLabelWidth = labelSize.width / 2
        let rawX = trackWidth * CGFloat(value) - halfLabelWidth
        return max(0, min(trackWidth - labelSize.width, rawX))
    }

    private func handleDrag(location: CGFloat, trackWidth: CGFloat) {
        let clampedPosition = max(0, min(trackWidth, location))
        let newValue = Float(clampedPosition / trackWidth)
      value = newValue
        onValueChanged(newValue)
    }
}

private struct LabelSizeKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        value = nextValue()
    }
}

// MARK: - LBSliderRowView

struct LBSliderRowView: View {
    let slider: LBSliderState
    let onValueChanged: (Float) -> Void

    @State private var currentValue: Float

    init(slider: LBSliderState, onValueChanged: @escaping (Float) -> Void) {
        self.slider = slider
        self.onValueChanged = onValueChanged
        self._currentValue = State(initialValue: slider.value)
    }

    private var computedDisplayValue: String {
        "\(Int((currentValue * 100).rounded()))%"
    }

    var body: some View {
        HStack(alignment: .sliderTrack, spacing: 4) {
            if !slider.label.isEmpty {
                Text(slider.label)
                    .font(.custom("Manrope-SemiBold", size: 11))
                    .foregroundColor(.white.opacity(0.68))
                    .fixedSize()
                    .alignmentGuide(.sliderTrack) { d in
                        d[.sliderTrack] - 17
                    }
            }
            LBCustomSlider(
                value: $currentValue,
                displayValue: computedDisplayValue,
                onValueChanged: onValueChanged
            )
            .onChange(of: slider.value) { newValue in
                currentValue = newValue
            }
        }
    }
}

struct LBParameterRegionView: View {
    let state: LBParameterControlState
    let onSliderChange: (String, Float) -> Void
    let onHoldBegin: () -> Void
    let onHoldEnd: () -> Void

    var body: some View {
        if state.isVisible {
            HStack(alignment: .sliderTrack, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(state.sliders) { slider in
                        LBSliderRowView(slider: slider) { newValue in
                            onSliderChange(slider.id, newValue)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                LBHoldToDisableButton(
                    onHoldBegin: onHoldBegin,
                    onHoldEnd: onHoldEnd
                )
                .frame(maxWidth: 30, alignment: .center)
                .alignmentGuide(.sliderTrack) { d in
                    // 让 Button 的中心对齐到 slider track 中心
                    d.height / 2 - 15
                }
            }
            .padding(.horizontal, LBEditorLayout.bottomPanelHorizontalPadding)
            .padding(.vertical, 12)
        }
    }
}
