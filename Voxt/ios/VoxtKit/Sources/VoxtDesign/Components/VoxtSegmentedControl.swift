import SwiftUI

/// An option shown inside `VoxtSegmentedControl`.
public struct VoxtSegmentOption<Value: Hashable & Sendable>: Identifiable, Sendable {
    public let value: Value
    public let title: String
    public let symbol: String?

    public var id: Value { value }

    public init(_ value: Value, title: String, symbol: String? = nil) {
        self.value = value
        self.title = title
        self.symbol = symbol
    }
}

/// Monochrome capsule segmented control with a sliding thumb,
/// unifying the mode switcher across the main app and the Voxt keyboard.
public struct VoxtSegmentedControl<Value: Hashable & Sendable>: View {
    public let options: [VoxtSegmentOption<Value>]
    @Binding public var selection: Value
    public var expandEqually: Bool
    public var onSelect: ((Value) -> Void)?

    @Environment(\.voxtTheme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var thumbNamespace

    public init(
        options: [VoxtSegmentOption<Value>],
        selection: Binding<Value>,
        expandEqually: Bool = true,
        onSelect: ((Value) -> Void)? = nil
    ) {
        self.options = options
        self._selection = selection
        self.expandEqually = expandEqually
        self.onSelect = onSelect
    }

    public var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                segment(option)
            }
        }
        .padding(3)
        .background(
            Capsule()
                .fill(theme.colors.pillTrack.color)
                .overlay(
                    Capsule()
                        .strokeBorder(theme.colors.chromeHairline.color, lineWidth: VoxtBorder.hairline)
                )
        )
        .opacity(isEnabled ? 1.0 : 0.5)
        .animation(VoxtMotion.resolved(VoxtMotion.snappy, reduceMotion: reduceMotion), value: selection)
    }

    private func segment(_ option: VoxtSegmentOption<Value>) -> some View {
        let selected = selection == option.value
        return Button {
            guard selection != option.value else { return }
            selection = option.value
            onSelect?(option.value)
        } label: {
            HStack(spacing: 5) {
                if let symbol = option.symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 12, weight: .semibold))
                }
                Text(option.title)
                    .font(.system(.footnote, design: .default).weight(selected ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(selected ? theme.colors.textPrimary.color : theme.colors.textSecondary.color)
            .padding(.horizontal, VoxtSpacing.sp3)
            .padding(.vertical, 7)
            .frame(maxWidth: expandEqually ? .infinity : nil)
            .background {
                if selected {
                    Capsule()
                        .fill(theme.colors.pillThumb.color)
                        .shadow(
                            color: .black.opacity(theme.isDark ? 0.30 : 0.08),
                            radius: 3,
                            x: 0,
                            y: 1
                        )
                        .matchedGeometryEffect(id: "voxtSegmentThumb", in: thumbNamespace)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
