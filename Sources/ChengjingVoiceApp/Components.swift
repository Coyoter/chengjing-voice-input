import SwiftUI
import ChengjingCore

// MARK: - Brand Logo (5 vertical capsules + 7-char title, Spec §04.3)

struct BrandLogoView: View {
    let palette: ChengjingPalette
    private let barHeights: [CGFloat] = [7, 16, 24, 16, 7]

    var body: some View {
        HStack(spacing: 9) {
            HStack(spacing: 2.3) {
                ForEach(Array(barHeights.enumerated()), id: \.offset) { _, h in
                    Capsule()
                        .fill(palette.marine)
                        .frame(width: 3.6, height: h)
                }
            }
            .frame(height: 24)
            .accessibilityHidden(true)

            Text(AppMetadata.displayName)
                .font(.system(size: 22, weight: .bold, design: .rounded))
                .tracking(-0.55)
                .foregroundStyle(palette.ink)
                .fixedSize()
        }
    }
}

// MARK: - Press Feedback Button Style (Spec §04.2: pressed opacity 0.62)

struct PressFadeButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.62 : 1.0)
    }
}

// MARK: - Settings Card Container (Spec §04.2: continuous corner 16, edge 0.85, shadow 2.8% r3 y2)

struct SurfaceCard<Content: View>: View {
    let palette: ChengjingPalette
    var cornerRadius: CGFloat = 16
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(palette.card)
                    .shadow(color: Color.black.opacity(0.028), radius: 3, x: 0, y: 2)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(palette.edge, lineWidth: 0.85)
            )
    }
}

// MARK: - Standard Settings Row & Divider (Spec §04.2: x98 text start, x712 control end)

struct SettingsRow<Control: View>: View {
    let palette: ChengjingPalette
    let iconName: String
    let title: String
    let subtitle: String
    var rowHeight: CGFloat = 57
    @ViewBuilder let control: () -> Control

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(palette.soft)
                if iconName == "command" {
                    Text("⌘")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(palette.marine)
                } else {
                    Image(systemName: iconName)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(palette.marine)
                }
            }
            .frame(width: 36, height: 36)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(palette.caption)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            control()
        }
        .padding(.horizontal, 20)
        .frame(height: rowHeight)
    }
}

struct RowDivider: View {
    let palette: ChengjingPalette
    var leadingInset: CGFloat = 70
    var trailingInset: CGFloat = 20

    var body: some View {
        Rectangle()
            .fill(palette.edge)
            .frame(height: 1)
            .padding(.leading, leadingInset)
            .padding(.trailing, trailingInset)
    }
}

// MARK: - Pill Button (Spec §04.2: height 32, hPad 15, font 12.5 semibold, gap 6)

enum PillStyle {
    case mint
    case soft
}

struct PillButton: View {
    let title: String
    var systemImage: String? = nil
    let style: PillStyle
    let palette: ChengjingPalette
    var isDisabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 12.5, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
            }
            .foregroundStyle(style == .mint ? palette.onMint : palette.marine)
            .padding(.horizontal, 15)
            .frame(height: 32)
            .background(
                Capsule(style: .continuous)
                    .fill(style == .mint ? palette.mint : palette.soft)
            )
            .opacity(isDisabled ? 0.45 : 1.0)
        }
        .buttonStyle(PressFadeButtonStyle())
        .disabled(isDisabled)
    }
}

// MARK: - Custom Toggle Switch (Spec §04.2: 44x25, 21pt white knob, 150ms, Space-accessible)

struct ChengjingToggleSwitch: View {
    @Binding var isOn: Bool
    let palette: ChengjingPalette
    let accessibilityLabelText: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            if reduceMotion {
                isOn.toggle()
            } else {
                withAnimation(.easeOut(duration: 0.15)) {
                    isOn.toggle()
                }
            }
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule(style: .continuous)
                    .fill(isOn ? palette.switchOn : palette.track)
                    .frame(width: 44, height: 25)
                Circle()
                    .fill(Color.white)
                    .frame(width: 21, height: 21)
                    .shadow(color: Color.black.opacity(0.14), radius: 2, x: 0, y: 1)
                    .padding(2)
            }
        }
        .buttonStyle(PressFadeButtonStyle())
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityValue(isOn ? "已開啟" : "已關閉")
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Segmented Control (Spec §04.2: h34, pad 3, corner 10, gap 1, thumb h28 r7.5, 140ms easeOut)

struct FixedWidthSegmentedControl<Option: Hashable>: View {
    struct Item: Identifiable {
        let id: Option
        let title: String
        var systemImage: String? = nil
        var tooltip: String? = nil
        var isDisabled: Bool = false
    }

    let items: [Item]
    let selected: Option
    let itemWidth: CGFloat?
    var horizontalPadding: CGFloat = 13
    let palette: ChengjingPalette
    let onSelect: (Option) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 1) {
            ForEach(items) { item in
                let isSelected = item.id == selected
                Button {
                    if reduceMotion {
                        onSelect(item.id)
                    } else {
                        withAnimation(.easeOut(duration: 0.14)) {
                            onSelect(item.id)
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        if let sysImg = item.systemImage {
                            Image(systemName: sysImg)
                                .font(.system(size: 12, weight: .medium))
                        }
                        if !item.title.isEmpty {
                            Text(item.title)
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(isSelected ? palette.ink : palette.caption)
                    .frame(width: itemWidth, height: 28)
                    .padding(.horizontal, itemWidth == nil ? horizontalPadding : 0)
                    .background(
                        Group {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                    .fill(palette.selected)
                                    .shadow(color: Color.black.opacity(0.065), radius: 1.4, x: 0, y: 0.7)
                            }
                        }
                    )
                    .opacity(item.isDisabled ? 0.45 : 1.0)
                }
                .buttonStyle(PressFadeButtonStyle())
                .disabled(item.isDisabled)
                .help(item.tooltip ?? "")
                .accessibilityLabel(item.tooltip ?? item.title)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(3)
        .frame(height: 34)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.track)
        )
    }
}

// MARK: - Keycap Badge (Spec §04.2: h20, hPad 6, corner 5, track fill, edge stroke, 11 medium rounded)

struct KeycapBadge: View {
    let text: String
    let palette: ChengjingPalette

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .foregroundStyle(palette.caption)
            .padding(.horizontal, 6)
            .frame(height: 20)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(palette.track)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(palette.edge, lineWidth: 1)
            )
    }
}

// MARK: - Live 11-bar Audio Waveform Meter (Spec §08: <=20Hz / 50ms, phase step 1.62 rad, 8 rad/s)

struct LiveWaveformMeter: View {
    let level: Float
    let color: Color
    var width: CGFloat = 49
    var height: CGFloat = 23
    var staticPreviewTime: Double? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let barCount = 11

    var body: some View {
        Group {
            if let fixedT = staticPreviewTime {
                bars(at: fixedT, animated: false)
            } else if reduceMotion {
                bars(at: 0, animated: false)
            } else {
                TimelineView(.periodic(from: .now, by: 0.05)) { context in
                    bars(at: context.date.timeIntervalSinceReferenceDate, animated: true)
                }
            }
        }
        .frame(width: width, height: height)
        .accessibilityHidden(true)
    }

    private func bars(at time: TimeInterval, animated: Bool) -> some View {
        let clampedLevel = CGFloat(min(1.0, max(0.0, level)))
        let slotWidth = width / CGFloat(barCount)
        let barWidth = slotWidth * 0.58
        let gap = slotWidth * 0.42

        return HStack(spacing: gap) {
            ForEach(0..<barCount, id: \.self) { (idx: Int) in
                let centerDist = abs(CGFloat(idx) - 5.0) / 5.0
                let envelope = 1.0 - 0.52 * centerDist * centerDist
                let phase = animated ? (Double(idx) * 1.62 + time * 8.0) : (Double(idx) * 1.62)
                let wave = CGFloat(0.5 + 0.5 * sin(phase))
                let dynamicSpan = (height - 3.0) * clampedLevel * envelope * (0.35 + 0.65 * wave)
                let barHeight = max(3.0, min(height, 3.0 + dynamicSpan))

                Capsule(style: .continuous)
                    .fill(color)
                    .frame(width: barWidth, height: barHeight)
            }
        }
    }
}

// MARK: - Subtle Dotted Spinner (matches design prototype spinner)

struct DottedSpinnerView: View {
    let color: Color
    var size: CGFloat = 14
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rotating = false

    var body: some View {
        Circle()
            .stroke(
                color,
                style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [2, 3.2])
            )
            .frame(width: size, height: size)
            .rotationEffect(.degrees(rotating && !reduceMotion ? 360 : 0))
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.linear(duration: 1.0).repeatForever(autoreverses: false)) {
                    rotating = true
                }
            }
            .accessibilityHidden(true)
    }
}
