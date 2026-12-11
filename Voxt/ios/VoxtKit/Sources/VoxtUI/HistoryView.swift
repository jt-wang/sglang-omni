import AVFoundation
import SwiftUI
import VoxtKit

/// The finished sessions, newest first.
struct HistoryView: View {
    @ObservedObject var model: AppModel
    @State private var confirmClear = false

    var body: some View {
        List {
            if !model.unsent.isEmpty {
                Section(L("Not sent")) {
                    ForEach(model.unsent) { take in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Label(take.feature.label, systemImage: take.feature.symbol)
                                Spacer()
                                Text(take.date, style: .relative)
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            Text(reason(take)).lineLimit(3)
                            HStack {
                                Text(L("%.1f s", take.seconds)).font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                if model.retryingID == take.id {
                                    ProgressView()
                                } else {
                                    Button(L("Retry"), systemImage: "arrow.clockwise") { Task { await model.retry(take) } }
                                        .buttonStyle(.borderless)
                                        .disabled(model.retryingID != nil)
                                }
                            }
                        }
                        .deleteDisabled(model.retryingID == take.id)
                    }
                    .onDelete { offsets in
                        model.deleteUnsent(Set(offsets.map { model.unsent[$0].id }))
                    }
                }
            }
            if model.history.isEmpty && model.unsent.isEmpty {
                Text(L("Your transcripts appear here."))
                    .foregroundStyle(.secondary)
            }
            ForEach(model.history) { entry in
                NavigationLink {
                    HistoryDetail(model: model, entry: entry)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Label(entry.feature.label, systemImage: entry.feature.symbol)
                            Spacer()
                            Text(entry.date, style: .relative)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        Text(entry.title.isEmpty ? entry.result : entry.title)
                            .lineLimit(3)
                    }
                }
            }
            .onDelete { offsets in
                model.deleteHistory(Set(offsets.map { model.history[$0].id }))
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
        case .recording, .archived: return ""
        }
    }
}

struct HistoryDetail: View {
    @ObservedObject var model: AppModel
    @State var entry: HistoryEntry
    @StateObject private var player = HistoryAudioPlayer()
    @State private var rerunning = false
    @State private var rerunError: String?
    @State private var exportedAudioURL: URL?
    @Environment(\.locale) private var locale

    private var hasSavedAudio: Bool { model.hasAudio(for: entry) }

    var body: some View {
        List {
            Section {
                if !entry.title.isEmpty {
                    Text(entry.title).font(.headline)
                }
                Text(entry.result).textSelection(.enabled)
                HStack {
                    Button(L("Copy"), systemImage: "doc.on.doc") { Clipboard.copy(entry.result) }
                    ShareLink(item: entry.result) { Label(L("Share"), systemImage: "square.and.arrow.up") }
                }
                .buttonStyle(.borderless)
            }
            if hasSavedAudio || !entry.speech.isEmpty {
                Section(L("Original audio")) {
                    if hasSavedAudio {
                        HStack(spacing: 12) {
                            Button(player.isPlaying ? L("Stop playback") : L("Play recording"),
                                   systemImage: player.isPlaying ? "stop.fill" : "play.fill") {
                                togglePlayback()
                            }
                            if let audioURL = exportedAudioURL {
                                ShareLink(item: audioURL) {
                                    Label(L("Export audio"), systemImage: "square.and.arrow.up")
                                }
                            }
                        }
                        .buttonStyle(.borderless)
                        Button {
                            Task { await rerunAudio() }
                        } label: {
                            Label(rerunning ? L("Re-running…") : L("Re-transcribe with current model"), systemImage: "arrow.clockwise")
                        }
                        .disabled(rerunning)
                    }
                    if !entry.speech.isEmpty {
                        Button {
                            Task { await rerunText() }
                        } label: {
                            Label(rerunning ? L("Re-running…") : L("Re-run language model"), systemImage: "sparkles")
                        }
                        .disabled(rerunning)
                    }
                    if let rerunError {
                        Text(rerunError).font(.footnote).foregroundStyle(.red)
                    }
                }
            }
            if !entry.warning.isEmpty {
                Section(L("Kept as recognised")) { Text(entry.warning).font(.callout) }
            }
            if !entry.source.isEmpty {
                Section(entry.feature == .rewrite ? L("Text to rewrite") : L("Text to translate")) {
                    Text(entry.source).textSelection(.enabled)
                }
            }
            if !entry.speech.isEmpty {
                Section(entry.feature == .rewrite ? L("Instruction") : L("What was recognised")) {
                    Text(entry.speech).textSelection(.enabled)
                }
            }
            Section {
                LabeledContent(L("Feature"), value: entry.feature.label)
                LabeledContent(L("Date"), value: entry.date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale)))
                LabeledContent(L("Duration"), value: L("%.1f s", entry.seconds))
            }
        }
        .navigationTitle(entry.feature.label)
        .inlineTitle()
        .onAppear {
            if hasSavedAudio && exportedAudioURL == nil {
                exportedAudioURL = model.exportAudioWAV(for: entry)
            }
        }
        .onDisappear { player.stop() }
    }

    private func togglePlayback() {
        if player.isPlaying { player.stop(); return }
        if exportedAudioURL == nil { exportedAudioURL = model.exportAudioWAV(for: entry) }
        guard let url = exportedAudioURL else { return }
        do { try player.play(url: url); rerunError = nil } catch { rerunError = error.localizedDescription }
    }

    private func rerunAudio() async {
        player.stop(); rerunning = true; rerunError = nil
        defer { rerunning = false }
        do { entry = try await model.retranscribeHistory(entry) } catch { rerunError = error.localizedDescription }
    }

    private func rerunText() async {
        rerunning = true; rerunError = nil
        defer { rerunning = false }
        do { entry = try await model.reprocessHistoryText(entry) } catch { rerunError = error.localizedDescription }
    }
}

@MainActor
private final class HistoryAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var isPlaying = false
    private var audioPlayer: AVAudioPlayer?
    func play(url: URL) throws {
        stop()
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
        #endif
        let p = try AVAudioPlayer(contentsOf: url)
        p.delegate = self
        p.prepareToPlay()
        guard p.play() else { throw CocoaError(.fileReadUnknown) }
        audioPlayer = p
        isPlaying = true
    }
    func stop() { audioPlayer?.stop(); audioPlayer = nil; isPlaying = false }
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in self?.isPlaying = false; self?.audioPlayer = nil }
    }
}
