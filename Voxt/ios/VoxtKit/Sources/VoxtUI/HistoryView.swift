import SwiftUI
import VoxtDesign
import VoxtKit

/// The finished sessions, newest first.
struct HistoryView: View {
    @ObservedObject var model: AppModel
    @State private var confirmClear = false
    @Environment(\.voxtTheme) private var theme

    var body: some View {
        Group {
            if model.history.isEmpty && model.unsent.isEmpty {
                VoxtEmptyState(symbol: "clock", title: L("Your transcripts appear here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(theme.colors.groupedCanvas.color.ignoresSafeArea())
            } else {
                List {
                    if !model.unsent.isEmpty {
                        Section {
                            ForEach(model.unsent) { take in
                                VStack(alignment: .leading, spacing: VoxtSpacing.sp2) {
                                    HStack {
                                        VoxtBadge(take.feature.label, symbol: take.feature.symbol)
                                        Spacer()
                                        Text(take.date, style: .relative)
                                            .voxtText(.caption)
                                            .foregroundStyle(theme.colors.textSecondary.color)
                                    }
                                    Text(reason(take))
                                        .voxtText(.body)
                                        .foregroundStyle(theme.colors.textPrimary.color)
                                        .lineLimit(3)
                                    HStack {
                                        Text(L("%.1f s", take.seconds))
                                            .voxtText(.caption)
                                            .foregroundStyle(theme.colors.textSecondary.color)
                                        Spacer()
                                        if model.retryingID == take.id {
                                            ProgressView()
                                                .tint(theme.colors.ink.color)
                                        } else {
                                            Button(L("Retry"), systemImage: "arrow.clockwise") { Task { await model.retry(take) } }
                                                .buttonStyle(.voxt(.secondary, size: .compact))
                                                .disabled(model.retryingID != nil)
                                        }
                                    }
                                }
                                .padding(.vertical, VoxtSpacing.sp1)
                                .deleteDisabled(model.retryingID == take.id)
                            }
                            .onDelete { offsets in
                                let ids = Set(offsets.compactMap { model.unsent.indices.contains($0) ? model.unsent[$0].id : nil })
                                if !ids.isEmpty { model.deleteUnsent(ids) }
                            }
                        } header: {
                            VoxtSectionHeader(L("Not sent"))
                                .textCase(nil)
                        }
                    }
                    ForEach(model.history) { entry in
                        NavigationLink {
                            HistoryDetail(entry: entry)
                        } label: {
                            VStack(alignment: .leading, spacing: VoxtSpacing.sp2) {
                                HStack {
                                    VoxtBadge(entry.feature.label, symbol: entry.feature.symbol)
                                    Spacer()
                                    Text(entry.date, style: .relative)
                                        .voxtText(.caption)
                                        .foregroundStyle(theme.colors.textSecondary.color)
                                }
                                Text(entry.title.isEmpty ? entry.result : entry.title)
                                    .voxtText(.body)
                                    .foregroundStyle(theme.colors.textPrimary.color)
                                    .lineLimit(3)
                            }
                            .padding(.vertical, VoxtSpacing.sp1)
                        }
                    }
                    .onDelete { offsets in
                        let ids = Set(offsets.compactMap { model.history.indices.contains($0) ? model.history[$0].id : nil })
                        if !ids.isEmpty { model.deleteHistory(ids) }
                    }
                }
                .voxtGroupedSurface()
            }
        }
        .navigationTitle(L("History"))
        .toolbar {
            if !model.history.isEmpty {
                Button(L("Clear"), role: .destructive) { confirmClear = true }
            }
        }
        .confirmationDialog(L("Delete the whole history?"), isPresented: $confirmClear, titleVisibility: .visible) {
            Button(L("Delete all"), role: .destructive) { model.clearHistory() }
        }
        .onAppear { model.reloadHistory() }
    }

    private func reason(_ take: Take) -> String {
        switch take.status {
        case .cancelled: return L("Cancelled")
        case .interrupted: return L("Interrupted")
        case .failed: return take.problem?.message ?? ""
        case .recording: return ""
        }
    }
}

struct HistoryDetail: View {
    var entry: HistoryEntry
    @Environment(\.locale) private var locale
    @Environment(\.voxtTheme) private var theme

    var body: some View {
        List {
            Section {
                if !entry.title.isEmpty {
                    Text(entry.title)
                        .voxtText(.cardTitle)
                        .foregroundStyle(theme.colors.textPrimary.color)
                }
                Text(entry.result)
                    .voxtText(.body)
                    .foregroundStyle(theme.colors.textPrimary.color)
                    .textSelection(.enabled)
                HStack(spacing: VoxtSpacing.sp2) {
                    VoxtCopyButton(title: L("Copy"), copiedTitle: L("Copied")) {
                        Clipboard.copy(entry.result)
                    }
                    ShareLink(item: entry.result) { Label(L("Share"), systemImage: "square.and.arrow.up") }
                        .buttonStyle(.voxt(.subtle, size: .compact))
                }
                .padding(.top, VoxtSpacing.sp1)
            }
            if !entry.warning.isEmpty {
                Section {
                    VoxtNotice(tone: .warning, message: entry.warning)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                } header: {
                    VoxtSectionHeader(L("Kept as recognised"))
                        .textCase(nil)
                }
            }
            if !entry.source.isEmpty {
                Section {
                    Text(entry.source)
                        .voxtText(.body)
                        .foregroundStyle(theme.colors.textPrimary.color)
                        .textSelection(.enabled)
                } header: {
                    VoxtSectionHeader(entry.feature == .rewrite ? L("Text to rewrite") : L("Text to translate"))
                        .textCase(nil)
                }
            }
            if !entry.speech.isEmpty {
                Section {
                    Text(entry.speech)
                        .voxtText(.body)
                        .foregroundStyle(theme.colors.textPrimary.color)
                        .textSelection(.enabled)
                } header: {
                    VoxtSectionHeader(entry.feature == .rewrite ? L("Instruction") : L("What was recognised"))
                        .textCase(nil)
                }
            }
            Section {
                LabeledContent(L("Feature")) {
                    VoxtBadge(entry.feature.label, symbol: entry.feature.symbol)
                }
                LabeledContent(L("Date")) {
                    Text(entry.date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale)))
                        .voxtText(.caption)
                        .foregroundStyle(theme.colors.textSecondary.color)
                }
                LabeledContent(L("Duration")) {
                    Text(L("%.1f s", entry.seconds))
                        .voxtText(.caption)
                        .foregroundStyle(theme.colors.textSecondary.color)
                }
            }
        }
        .voxtGroupedSurface()
        .navigationTitle(entry.feature.label)
        .inlineTitle()
    }
}
