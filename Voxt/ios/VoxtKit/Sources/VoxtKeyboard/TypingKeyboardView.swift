import SwiftUI
import VoxtBridge
import VoxtDesign
import VoxtIME
#if os(iOS)
import UIKit
#endif

/// Apple-native-proportioned 26-key typing surface for `VoxtKeyboard`.
///
/// Matches standard iOS portrait keyboard geometry (264 pt on iPhone, 316 pt on iPad):
/// - 44 pt candidate / quick-action bar
/// - 42 pt keycaps with 12 pt vertical row spacing and 6 pt horizontal key gaps (5 pt on narrow screens)
/// - Uniform letter key width across all three letter rows, centered Row 2 stagger, and 12 pt side buffers
///   separating Shift / Delete from Z / M to prevent mistaps
/// - Expanded invisible hit targets covering half of each surrounding gap so taps between keys never drop
struct TypingKeyboardView: View {
    @ObservedObject var typing: TypingController
    let language: String
    let showsNextKeyboard: Bool
    let nextKeyboard: () -> Void
    let returnKeyTitle: String?
    let returnKeyProminent: Bool
    #if os(iOS)
    let makeNextKeyboardButton: (() -> UIButton)?
    #endif
    let switchToVoice: () -> Void

    @Environment(\.voxtTheme) private var theme

    private static let letterRows: [[String]] = [
        ["q", "w", "e", "r", "t", "y", "u", "i", "o", "p"],
        ["a", "s", "d", "f", "g", "h", "j", "k", "l"],
        ["z", "x", "c", "v", "b", "n", "m"],
    ]

    private static let quickPunctCN: [String] = ["，", "。", "？", "！"]

    private static let xiaoheHints: [String: String] = [
        "q": "iu", "w": "ei", "e": "e", "r": "uan", "t": "ue", "y": "un", "u": "sh", "i": "ch", "o": "uo", "p": "ie",
        "a": "a", "s": "ong", "d": "ai", "f": "en", "g": "eng", "h": "ang", "j": "an", "k": "ing", "l": "iang",
        "z": "ou", "x": "ia", "c": "ao", "v": "zh", "b": "in", "n": "iao", "m": "ian",
    ]

    private static let numberRowsCN: [[String]] = [
        ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"],
        ["-", "/", "：", "；", "（", "）", "¥", "@", "“", "”"],
        ["。", "，", "、", "？", "！", "…", "—"],
    ]

    private static let numberRowsEN: [[String]] = [
        ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"],
        ["-", "/", ":", ";", "(", ")", "$", "&", "@", "\""],
        [".", ",", "?", "!", "'", "_", "~"],
    ]

    private static let symbolRowsCN: [[String]] = [
        ["【", "】", "｛", "｝", "#", "%", "^", "*", "+", "="],
        ["_", "\\", "|", "~", "《", "》", "€", "£", "\u{2022}", "\u{00B7}"],
        ["。", "，", "、", "？", "！", "‘", "’"],
    ]

    private static let symbolRowsEN: [[String]] = [
        ["[", "]", "{", "}", "#", "%", "^", "*", "+", "="],
        ["_", "\\", "|", "~", "<", ">", "€", "£", "¥", "\u{2022}"],
        [".", ",", "?", "!", "'", "`", "\""],
    ]

    private struct LayoutMetrics {
        let totalWidth: CGFloat
        let sideMargin: CGFloat
        let keyGap: CGFloat
        let rowGap: CGFloat
        let keyHeight: CGFloat
        let keyWidth: CGFloat
        let row3SideWidth: CGFloat
        let row3GuardGap: CGFloat
        let cornerRadius: CGFloat
        let isPad: Bool

        init(size: CGSize) {
            let clampedWidth = min(max(size.width, 320), 680)
            let pad = size.height >= 295 || size.width >= 600
            self.isPad = pad
            self.totalWidth = clampedWidth
            self.sideMargin = pad ? 6 : 3
            self.keyGap = pad ? 8 : (clampedWidth >= 380 ? 6 : 5)
            self.rowGap = pad ? 12 : 12
            // 44 pt bar + 8 pt top + 4 * keyHeight + 3 * rowGap + 8 pt bottom = total height
            let availableKeyArea = max(180, size.height - 44 - 14)
            let computedRowH = floor((availableKeyArea - self.rowGap * 3) / 4)
            self.keyHeight = min(pad ? 52 : 43, max(38, computedRowH))
            let usable = clampedWidth - self.sideMargin * 2
            self.keyWidth = floor((usable - self.keyGap * 9) / 10)
            let sevenWidth = self.keyWidth * 7 + self.keyGap * 6
            let remainingPerSide = floor((usable - sevenWidth) / 2)
            // Apple native 12 pt protective gap between Shift/Delete and Z/M
            let guardGap: CGFloat = pad ? 14 : 12
            let sideW = max(38, remainingPerSide - guardGap)
            self.row3SideWidth = sideW
            self.row3GuardGap = max(6, remainingPerSide - sideW)
            self.cornerRadius = pad ? 6 : 5
        }
    }

    var body: some View {
        GeometryReader { geo in
            let metrics = LayoutMetrics(size: geo.size)
            VStack(spacing: 0) {
                candidateHeader
                    .frame(height: 44)
                if typing.expandedCandidates && typing.isComposing {
                    expandedCandidateGrid(metrics: metrics)
                        .frame(maxHeight: .infinity)
                        .padding(.horizontal, metrics.sideMargin)
                        .padding(.bottom, 6)
                } else {
                    keyArea(metrics: metrics)
                        .padding(.top, 6)
                        .padding(.bottom, 4)
                        .padding(.horizontal, metrics.sideMargin)
                }
            }
            .frame(width: metrics.totalWidth, height: geo.size.height, alignment: .top)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    // MARK: - 44 pt Native Candidate & Quick-Action Bar

    private var candidateHeader: some View {
        HStack(spacing: 6) {
            if typing.isComposing {
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: typing.preedit)
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(theme.colors.textSecondary.color)
                        .lineLimit(1)
                        .padding(.leading, 8)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(Array(typing.candidates.enumerated()), id: \.offset) { idx, cand in
                                Button {
                                    VoxtHaptics.selection()
                                    typing.selectCandidate(cand)
                                } label: {
                                    Text(verbatim: cand.text)
                                        .font(.system(size: 18, weight: idx == 0 ? .semibold : .regular))
                                        .foregroundStyle(idx == 0 ? theme.colors.textPrimary.color : theme.colors.textPrimary.color.opacity(0.88))
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 2)
                                        .background(
                                            idx == 0
                                                ? RoundedRectangle(cornerRadius: 7, style: .continuous).fill(pillFill)
                                                : nil
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 4)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    VoxtHaptics.selection()
                    typing.toggleExpandedCandidates()
                } label: {
                    Image(systemName: typing.expandedCandidates ? "chevron.up" : "chevron.down")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.colors.textSecondary.color)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(pillFill))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(K("More candidates"))
            } else {
                if !typing.associations.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(typing.associations, id: \.self) { word in
                                Button {
                                    VoxtHaptics.selection()
                                    typing.selectAssociation(word)
                                } label: {
                                    Text(verbatim: word)
                                        .font(.system(size: 17, weight: .regular))
                                        .foregroundStyle(theme.colors.textPrimary.color)
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 5)
                                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(pillFill))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 4)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else if typing.inputLanguage == .chinese {
                    // Quick 1-tap Chinese punctuation strip (keeps Row 4 spacious like Apple native keyboard)
                    HStack(spacing: 6) {
                        ForEach(Self.quickPunctCN, id: \.self) { p in
                            Button {
                                playKeyFeedback()
                                typing.tapSymbol(p)
                            } label: {
                                Text(verbatim: p)
                                    .font(.system(size: 17, weight: .regular))
                                    .foregroundStyle(theme.colors.textPrimary.color)
                                    .frame(width: 34, height: 30)
                                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(pillFill))
                            }
                            .buttonStyle(TypingKeyTapStyle())
                        }
                    }
                    .padding(.leading, 4)
                    Spacer(minLength: 4)
                } else if typing.inputLanguage == .english && !typing.englishSuggestions.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(typing.englishSuggestions, id: \.self) { word in
                                Button {
                                    VoxtHaptics.selection()
                                    typing.selectEnglishSuggestion(word)
                                } label: {
                                    Text(verbatim: word)
                                        .font(.system(size: 16, weight: .regular))
                                        .foregroundStyle(theme.colors.textPrimary.color)
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 5)
                                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(pillFill))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 4)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text("Voxt")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(theme.colors.textSecondary.color)
                        .padding(.leading, 8)
                    Spacer(minLength: 4)
                }

                if typing.inputLanguage == .chinese {
                    schemeToggleButton
                }

                Button {
                    VoxtHaptics.selection()
                    typing.commitPendingForModeSwitch()
                    switchToVoice()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "waveform")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text(K("Voice"))
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .foregroundStyle(theme.colors.textPrimary.color)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(pillFill))
                }
                .buttonStyle(TypingKeyTapStyle())
                .accessibilityLabel(K("Voice mode"))
            }
        }
        .padding(.horizontal, 6)
    }

    private var schemeToggleButton: some View {
        Text(typing.chineseScheme == .xiaohe ? K("Xiaohe") : K("Pinyin"))
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(theme.colors.textPrimary.color)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(pillFill))
            .contentShape(Capsule())
            .onTapGesture {
                VoxtHaptics.selection()
                typing.toggleChineseScheme()
            }
            .onLongPressGesture(minimumDuration: 0.45) {
                if typing.chineseScheme == .xiaohe {
                    VoxtHaptics.selection()
                    typing.toggleXiaoheHints()
                }
            }
            .accessibilityAddTraits(.isButton)
    }

    // MARK: - Expanded Candidate Grid

    private func expandedCandidateGrid(metrics: LayoutMetrics) -> some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 58), spacing: 6)], spacing: 6) {
                ForEach(Array(typing.candidates.enumerated()), id: \.offset) { idx, cand in
                    Button {
                        VoxtHaptics.selection()
                        typing.selectCandidate(cand)
                    } label: {
                        Text(verbatim: cand.text)
                            .font(.system(size: 18, weight: idx == 0 ? .semibold : .regular))
                            .foregroundStyle(theme.colors.textPrimary.color)
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .padding(.horizontal, 8)
                            .background(TypingKeySurface(prominent: true, isDark: theme.isDark, cornerRadius: metrics.cornerRadius))
                    }
                    .buttonStyle(TypingKeyTapStyle())
                }
            }
            .padding(.top, 4)
        }
    }

    // MARK: - 4-Row Apple-Native Proportioned Key Area

    private func keyArea(metrics: LayoutMetrics) -> some View {
        VStack(spacing: metrics.rowGap) {
            switch typing.layer {
            case .letters:
                letterRowsView(metrics: metrics)
            case .numbers:
                symbolRowsView(typing.inputLanguage == .chinese ? Self.numberRowsCN : Self.numberRowsEN, isSymbols: false, metrics: metrics)
            case .symbols:
                symbolRowsView(typing.inputLanguage == .chinese ? Self.symbolRowsCN : Self.symbolRowsEN, isSymbols: true, metrics: metrics)
            }
            bottomRow(metrics: metrics)
                .frame(height: metrics.keyHeight)
        }
    }

    private func letterRowsView(metrics: LayoutMetrics) -> some View {
        let showHints = typing.inputLanguage == .chinese && typing.chineseScheme == .xiaohe && typing.showXiaoheHints
        let uppercase = typing.inputLanguage == .english && typing.shift != .off
        let expandH = metrics.keyGap / 2
        let expandV = metrics.rowGap / 2

        return Group {
            // Row 1: q..p (10 uniform keys)
            HStack(spacing: metrics.keyGap) {
                ForEach(Self.letterRows[0], id: \.self) { key in
                    TypingLetterKey(
                        label: uppercase ? key.uppercased() : key,
                        hint: showHints ? Self.xiaoheHints[key] : nil,
                        isDark: theme.isDark,
                        cornerRadius: metrics.cornerRadius,
                        expandH: expandH,
                        expandV: expandV
                    ) {
                        typing.tapLetter(key)
                    }
                    .frame(width: metrics.keyWidth, height: metrics.keyHeight)
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)

            // Row 2: a..l (9 uniform keys, exact Apple half-key stagger)
            HStack(spacing: metrics.keyGap) {
                ForEach(Self.letterRows[1], id: \.self) { key in
                    TypingLetterKey(
                        label: uppercase ? key.uppercased() : key,
                        hint: showHints ? Self.xiaoheHints[key] : nil,
                        isDark: theme.isDark,
                        cornerRadius: metrics.cornerRadius,
                        expandH: expandH,
                        expandV: expandV
                    ) {
                        typing.tapLetter(key)
                    }
                    .frame(width: metrics.keyWidth, height: metrics.keyHeight)
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)

            // Row 3: Shift + 12pt guard + z..m (uniform keyWidth) + 12pt guard + Delete
            HStack(spacing: 0) {
                TypingSpecialKey(
                    isDark: theme.isDark,
                    active: typing.shift != .off && typing.inputLanguage == .english,
                    cornerRadius: metrics.cornerRadius,
                    expandH: 3,
                    expandV: expandV
                ) {
                    typing.tapShift()
                } label: {
                    if typing.inputLanguage == .chinese && typing.isComposing {
                        Text(verbatim: "'")
                            .font(.system(size: 20, weight: .semibold, design: .rounded))
                    } else {
                        Image(systemName: shiftSymbolName)
                            .font(.system(size: 17, weight: .medium))
                    }
                }
                .frame(width: metrics.row3SideWidth, height: metrics.keyHeight)
                .accessibilityLabel(K("Shift"))

                Spacer(minLength: metrics.row3GuardGap)

                HStack(spacing: metrics.keyGap) {
                    ForEach(Self.letterRows[2], id: \.self) { key in
                        TypingLetterKey(
                            label: uppercase ? key.uppercased() : key,
                            hint: showHints ? Self.xiaoheHints[key] : nil,
                            isDark: theme.isDark,
                            cornerRadius: metrics.cornerRadius,
                            expandH: expandH,
                            expandV: expandV
                        ) {
                            typing.tapLetter(key)
                        }
                        .frame(width: metrics.keyWidth, height: metrics.keyHeight)
                    }
                }

                Spacer(minLength: metrics.row3GuardGap)

                TypingBackspaceKey(
                    isDark: theme.isDark,
                    cornerRadius: metrics.cornerRadius,
                    expandH: 3,
                    expandV: expandV,
                    action: { typing.tapBackspace() }
                )
                .frame(width: metrics.row3SideWidth, height: metrics.keyHeight)
                .accessibilityLabel(K("Delete"))
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func symbolRowsView(_ rows: [[String]], isSymbols: Bool, metrics: LayoutMetrics) -> some View {
        let expandH = metrics.keyGap / 2
        let expandV = metrics.rowGap / 2
        let symKeyWidth = floor((metrics.totalWidth - metrics.sideMargin * 2 - metrics.row3SideWidth * 2 - metrics.row3GuardGap * 2 - metrics.keyGap * 6) / 7)

        return Group {
            HStack(spacing: metrics.keyGap) {
                ForEach(rows[0], id: \.self) { sym in
                    TypingLetterKey(label: sym, hint: nil, isDark: theme.isDark, cornerRadius: metrics.cornerRadius, expandH: expandH, expandV: expandV) {
                        typing.tapSymbol(sym)
                    }
                    .frame(width: metrics.keyWidth, height: metrics.keyHeight)
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)

            HStack(spacing: metrics.keyGap) {
                ForEach(rows[1], id: \.self) { sym in
                    TypingLetterKey(label: sym, hint: nil, isDark: theme.isDark, cornerRadius: metrics.cornerRadius, expandH: expandH, expandV: expandV) {
                        typing.tapSymbol(sym)
                    }
                    .frame(width: metrics.keyWidth, height: metrics.keyHeight)
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)

            HStack(spacing: 0) {
                TypingSpecialKey(isDark: theme.isDark, active: false, cornerRadius: metrics.cornerRadius, expandH: 3, expandV: expandV) {
                    typing.setLayer(isSymbols ? .numbers : .symbols)
                } label: {
                    Text(verbatim: isSymbols ? "123" : "#+=")
                        .font(.system(size: 14.5, weight: .medium))
                }
                .frame(width: metrics.row3SideWidth, height: metrics.keyHeight)

                Spacer(minLength: metrics.row3GuardGap)

                HStack(spacing: metrics.keyGap) {
                    ForEach(rows[2], id: \.self) { sym in
                        TypingLetterKey(label: sym, hint: nil, isDark: theme.isDark, cornerRadius: metrics.cornerRadius, expandH: expandH, expandV: expandV) {
                            typing.tapSymbol(sym)
                        }
                        .frame(width: max(metrics.keyWidth, symKeyWidth), height: metrics.keyHeight)
                    }
                }

                Spacer(minLength: metrics.row3GuardGap)

                TypingBackspaceKey(isDark: theme.isDark, cornerRadius: metrics.cornerRadius, expandH: 3, expandV: expandV, action: { typing.tapBackspace() })
                    .frame(width: metrics.row3SideWidth, height: metrics.keyHeight)
                    .accessibilityLabel(K("Delete"))
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func bottomRow(metrics: LayoutMetrics) -> some View {
        let isCN = typing.inputLanguage == .chinese
        let isLetters = typing.layer == .letters
        let effectiveReturnLabel = typing.isComposing ? K("Confirm") : (returnKeyTitle ?? K("Return"))
        let highlightReturn = typing.isComposing || returnKeyProminent
        let expandV = metrics.rowGap / 2

        return HStack(spacing: metrics.keyGap) {
            TypingSpecialKey(isDark: theme.isDark, active: false, cornerRadius: metrics.cornerRadius, expandH: 2, expandV: expandV) {
                typing.setLayer(isLetters ? .numbers : .letters)
            } label: {
                Text(verbatim: isLetters ? "123" : "ABC")
                    .font(.system(size: 15, weight: .medium))
            }
            .frame(width: metrics.isPad ? 58 : 46, height: metrics.keyHeight)

            TypingSpecialKey(isDark: theme.isDark, active: false, cornerRadius: metrics.cornerRadius, expandH: 2, expandV: expandV) {
                typing.toggleInputLanguage()
            } label: {
                Text(verbatim: isCN ? "中/En" : "En/中")
                    .font(.system(size: 13.5, weight: .medium))
            }
            .frame(width: metrics.isPad ? 62 : 48, height: metrics.keyHeight)

            if showsNextKeyboard {
                #if os(iOS)
                if let makeNextKeyboardButton {
                    TypingNativeGlobeKey(
                        isDark: theme.isDark,
                        cornerRadius: metrics.cornerRadius,
                        accessibilityLabel: K("Next keyboard"),
                        makeButton: makeNextKeyboardButton
                    )
                    .frame(width: metrics.isPad ? 50 : 42, height: metrics.keyHeight)
                } else {
                    TypingSpecialKey(isDark: theme.isDark, active: false, cornerRadius: metrics.cornerRadius, expandH: 2, expandV: expandV, action: nextKeyboard) {
                        Image(systemName: "globe")
                            .font(.system(size: 17, weight: .medium))
                    }
                    .frame(width: metrics.isPad ? 50 : 42, height: metrics.keyHeight)
                    .accessibilityLabel(K("Next keyboard"))
                }
                #else
                TypingSpecialKey(isDark: theme.isDark, active: false, cornerRadius: metrics.cornerRadius, expandH: 2, expandV: expandV, action: nextKeyboard) {
                    Image(systemName: "globe")
                        .font(.system(size: 17, weight: .medium))
                }
                .frame(width: metrics.isPad ? 50 : 42, height: metrics.keyHeight)
                .accessibilityLabel(K("Next keyboard"))
                #endif
            }

            // Spacious Apple-native Spacebar (tap for space / commit, horizontal drag to move cursor)
            TypingSpacebarKey(
                title: spaceTitle,
                isDark: theme.isDark,
                cornerRadius: metrics.cornerRadius,
                expandV: expandV,
                canSlideCursor: !typing.isComposing,
                onTap: {
                    playKeyFeedback()
                    typing.tapSpace()
                },
                onMoveCursor: { delta in
                    VoxtHaptics.selection()
                    typing.moveCursor(by: delta)
                }
            )
            .frame(height: metrics.keyHeight)

            // Spacious Apple-native Return / Confirm key
            TypingSpecialKey(isDark: theme.isDark, active: highlightReturn, cornerRadius: metrics.cornerRadius, expandH: 2, expandV: expandV) {
                typing.tapReturn()
            } label: {
                Text(verbatim: effectiveReturnLabel)
                    .font(.system(size: 15, weight: highlightReturn ? .semibold : .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(width: metrics.isPad ? 104 : 84, height: metrics.keyHeight)
        }
    }

    private var spaceTitle: String {
        if typing.inputLanguage == .english {
            return K("space")
        }
        return typing.chineseScheme == .xiaohe ? K("Xiaohe") : K("Pinyin")
    }

    private var shiftSymbolName: String {
        switch typing.shift {
        case .off: return "shift"
        case .once: return "shift.fill"
        case .capsLock: return "capslock.fill"
        }
    }

    private var pillFill: Color {
        theme.isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.065)
    }

    private func K(_ key: String) -> String {
        KeyboardView.localized(key, language: language)
    }
}

@MainActor
private func playKeyFeedback() {
    VoxtHaptics.keyClick()
    VoxtHaptics.lightImpact()
}

private struct TypingSpacebarKey: View {
    let title: String
    let isDark: Bool
    let cornerRadius: CGFloat
    let expandV: CGFloat
    let canSlideCursor: Bool
    let onTap: () -> Void
    let onMoveCursor: (Int) -> Void

    @Environment(\.voxtTheme) private var theme
    @State private var isPressed = false
    @State private var isSliding = false
    @State private var lastSteppedX: CGFloat = 0

    private static let slideActivationDistance: CGFloat = 14
    private static let pointsPerCursorStep: CGFloat = 12

    var body: some View {
        Text(verbatim: title)
            .font(.system(size: 15, weight: .regular))
            .foregroundStyle(theme.colors.textPrimary.color)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(TypingKeySurface(prominent: true, isDark: isDark, cornerRadius: cornerRadius, pressed: isPressed))
            .scaleEffect(isPressed && !isSliding ? 0.985 : 1)
            .animation(.easeOut(duration: 0.05), value: isPressed)
            .padding(.vertical, -expandV)
            .contentShape(Rectangle())
            .padding(.vertical, expandV)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !isPressed {
                            isPressed = true
                            isSliding = false
                            lastSteppedX = value.location.x
                        }
                        guard canSlideCursor else { return }
                        let totalDX = value.translation.width
                        if !isSliding, abs(totalDX) >= Self.slideActivationDistance {
                            isSliding = true
                            lastSteppedX = value.location.x
                            let initialStep = totalDX > 0 ? 1 : -1
                            onMoveCursor(initialStep)
                            return
                        }
                        if isSliding {
                            let dx = value.location.x - lastSteppedX
                            let steps = Int((dx / Self.pointsPerCursorStep).rounded(.towardZero))
                            if steps != 0 {
                                lastSteppedX += CGFloat(steps) * Self.pointsPerCursorStep
                                onMoveCursor(steps)
                            }
                        }
                    }
                    .onEnded { _ in
                        let didSlide = isSliding
                        isPressed = false
                        isSliding = false
                        if !didSlide {
                            onTap()
                        }
                    }
            )
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onTap() }
    }
}

private struct TypingLetterKey: View {
    let label: String
    let hint: String?
    let isDark: Bool
    let cornerRadius: CGFloat
    let expandH: CGFloat
    let expandV: CGFloat
    let action: () -> Void

    var body: some View {
        Button {
            playKeyFeedback()
            action()
        } label: {
            ZStack {
                TypingKeySurface(prominent: true, isDark: isDark, cornerRadius: cornerRadius)
                Text(verbatim: label)
                    .font(.system(size: 22, weight: .regular))
                    .foregroundStyle(Color.primary)
                    .offset(y: hint == nil ? 0 : 2)
            }
            .overlay(alignment: .topTrailing) {
                if let hint, !hint.isEmpty {
                    Text(verbatim: hint)
                        .font(.system(size: 8.5, weight: .medium, design: .rounded))
                        .foregroundStyle(Color.secondary.opacity(0.62))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .padding(.top, 2)
                        .padding(.trailing, 2.5)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Expand hit area into half of each adjacent gap without changing visual size
            .padding(.horizontal, -expandH)
            .padding(.vertical, -expandV)
            .contentShape(Rectangle())
            .padding(.horizontal, expandH)
            .padding(.vertical, expandV)
        }
        .buttonStyle(TypingKeyTapStyle())
    }
}

private struct TypingSpecialKey<Label: View>: View {
    let isDark: Bool
    let active: Bool
    let cornerRadius: CGFloat
    let expandH: CGFloat
    let expandV: CGFloat
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        Button {
            playKeyFeedback()
            action()
        } label: {
            label()
                .foregroundStyle(active ? (isDark ? Color.black : Color.white) : Color.primary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(TypingKeySurface(prominent: false, isDark: isDark, cornerRadius: cornerRadius, highlighted: active))
                .padding(.horizontal, -expandH)
                .padding(.vertical, -expandV)
                .contentShape(Rectangle())
                .padding(.horizontal, expandH)
                .padding(.vertical, expandV)
        }
        .buttonStyle(TypingKeyTapStyle())
    }
}

private struct TypingBackspaceKey: View {
    let isDark: Bool
    let cornerRadius: CGFloat
    let expandH: CGFloat
    let expandV: CGFloat
    let action: () -> Void

    @State private var repeating: Task<Void, Never>?
    @GestureState private var pressing = false

    var body: some View {
        let pressed = repeating != nil
        Image(systemName: "delete.left")
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(Color.primary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(TypingKeySurface(prominent: false, isDark: isDark, cornerRadius: cornerRadius, highlighted: false, pressed: pressed))
            .scaleEffect(pressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.08), value: pressed)
            .padding(.horizontal, -expandH)
            .padding(.vertical, -expandV)
            .contentShape(Rectangle())
            .padding(.horizontal, expandH)
            .padding(.vertical, expandV)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($pressing) { _, state, _ in
                        state = true
                    }
                    .onChanged { _ in
                        guard repeating == nil else { return }
                        playKeyFeedback()
                        action()
                        repeating = Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(420))
                            while !Task.isCancelled {
                                action()
                                try? await Task.sleep(for: .milliseconds(80))
                            }
                        }
                    }
                    .onEnded { _ in
                        stopRepeating()
                    }
            )
            .onChange(of: pressing) { _, active in
                if !active { stopRepeating() }
            }
            .onDisappear { stopRepeating() }
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
    }

    private func stopRepeating() {
        repeating?.cancel()
        repeating = nil
    }
}

#if os(iOS)
private struct TypingNativeGlobeKey: View {
    let isDark: Bool
    let cornerRadius: CGFloat
    let accessibilityLabel: String
    let makeButton: () -> UIButton

    var body: some View {
        ZStack {
            TypingKeySurface(prominent: false, isDark: isDark, cornerRadius: cornerRadius)
            Image(systemName: "globe")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(Color.primary)
                .allowsHitTesting(false)
            TypingGlobeButtonOverlay(makeButton: makeButton)
        }
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(.isButton)
    }
}

private struct TypingGlobeButtonOverlay: UIViewRepresentable {
    let makeButton: () -> UIButton

    func makeUIView(context: Context) -> UIButton {
        let button = makeButton()
        button.backgroundColor = .clear
        button.setTitle(nil, for: .normal)
        button.setImage(nil, for: .normal)
        return button
    }

    func updateUIView(_ uiView: UIButton, context: Context) {}
}
#endif

private struct TypingKeySurface: View {
    let prominent: Bool
    let isDark: Bool
    let cornerRadius: CGFloat
    var highlighted: Bool = false
    var pressed: Bool = false

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(fill)
            .shadow(
                color: .black.opacity(prominent ? (isDark ? 0.45 : 0.32) : (isDark ? 0.35 : 0.22)),
                radius: 0,
                x: 0,
                y: 1
            )
    }

    private var fill: Color {
        if highlighted {
            return isDark ? Color.white.opacity(0.90) : Color(white: 0.14)
        }
        switch (isDark, prominent, pressed) {
        case (true, true, false): return Color.white.opacity(0.28)
        case (true, true, true): return Color.white.opacity(0.42)
        case (true, false, false): return Color.white.opacity(0.14)
        case (true, false, true): return Color.white.opacity(0.26)
        case (false, true, false): return Color.white
        case (false, true, true): return Color(white: 0.84)
        case (false, false, false): return Color(red: 0.67, green: 0.70, blue: 0.74, opacity: 0.65)
        case (false, false, true): return Color(red: 0.58, green: 0.61, blue: 0.66, opacity: 0.80)
        }
    }
}

private struct TypingKeyTapStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .brightness(configuration.isPressed ? -0.06 : 0)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.05), value: configuration.isPressed)
    }
}
