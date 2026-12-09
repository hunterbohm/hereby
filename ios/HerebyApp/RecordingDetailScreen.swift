@preconcurrency import AVFoundation
import HerebyCore
import Observation
import SwiftUI

/// One past recording: play it, read what was noted or what was said, send it again, or delete it.
struct RecordingDetailScreen: View {
    @Environment(AppStore.self) private var store
    let id: String

    fileprivate enum Pane: String, CaseIterable { case notes = "Notes", transcript = "Transcript" }

    @State private var player = AudioPlayer()
    @State private var levels: [Double] = []
    /// Nil until the owner picks: notes when there are any, else the transcript.
    @State private var picked: Pane?
    @State private var confirmingDelete = false

    var body: some View {
        Group {
            if let recording = store.recording(id) {
                detail(recording)
            } else {
                Color.clear
            }
        }
        .background(Palette.paper.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .task {
            let url = store.audioURL(for: id)
            player.load(url, fallbackDuration: store.recording(id)?.duration ?? 0)
            if store.isDemo {
                // The demo's audio is a hum, so its picture is invented like the rest of the demo.
                let offset = id.unicodeScalars.reduce(0) { $0 + Int($1.value) }
                levels = (0..<AudioLevels.steps).map { Waveform.demoLevel(at: $0 + offset) }
            } else if let url {
                levels = await AudioLevels.read(url)
            }
        }
        .onDisappear { player.stop() }
    }

    private func detail(_ recording: LocalRecording) -> some View {
        let hasNotes = !recording.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let pane = hasNotes ? picked ?? .notes : .transcript
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(recording.title)
                        .font(Typo.title)
                        .foregroundStyle(Palette.primary)
                        .accessibilityAddTraits(.isHeader)
                    syncLine(recording).padding(.top, 4)
                }
                .padding(.horizontal, 4)

                Player(player: player, levels: levels, marks: recording.marks).padding(.top, 16)

                if hasNotes {
                    Picker("Show", selection: Binding { pane } set: { picked = $0 }) {
                        ForEach(Pane.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .padding(.top, 20)
                    .sensoryFeedback(.selection, trigger: pane)
                } else {
                    SectionLabel("Transcript").padding(.top, 28).padding(.leading, 4)
                }

                Group {
                    switch pane {
                    case .notes:
                        Text(recording.notes)
                            .font(Typo.body)
                            .lineSpacing(5)
                            .foregroundStyle(Palette.primary)
                            .textSelection(.enabled)
                    case .transcript:
                        if recording.lines.isEmpty {
                            Text("No transcript was made for this recording.")
                                .font(Typo.body)
                                .foregroundStyle(Palette.secondary)
                        } else {
                            VStack(alignment: .leading, spacing: 16) {
                                ForEach(Array(recording.lines.enumerated()), id: \.offset) { _, line in
                                    Button { player.seek(to: line.t0, play: true) } label: {
                                        TranscriptLine(seconds: line.t0, text: line.text, dim: false)
                                    }
                                    .buttonStyle(PressStyle())
                                    .disabled(!player.isReady)
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
                .padding(.top, 16)

                Button("Delete recording", role: .destructive) { confirmingDelete = true }
                    .font(Typo.body)
                    .foregroundStyle(Palette.bad)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .padding(.top, 32)
            }
            .padding(.horizontal, Space.margin)
            .padding(.bottom, 32)
        }
        .topFade()
        .confirmationDialog("Delete this recording?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete from this iPhone", role: .destructive) {
                player.stop()
                store.deleteRecording(id)
            }
        } message: {
            Text(recording.sync == .synced ? "The copy on your Mac stays." : "It hasn't reached your Mac, so this removes the only copy.")
        }
    }

    /// When it was recorded and how long it runs, with where it stands with the Mac at the end of the line. A failed
    /// send takes a line of its own to say why and to retry.
    @ViewBuilder
    private func syncLine(_ recording: LocalRecording) -> some View {
        let when = Text("\(Format.day(recording.startedAt)) at \(Format.time(recording.startedAt)) · \(Format.length(recording.duration))")
            .font(Typo.meta)
            .foregroundStyle(Palette.secondary)
        if case .failed(let reason) = recording.sync, store.pairing != nil {
            when
            HStack(alignment: .center, spacing: 12) {
                Text("Not sent to your Mac. \(reason)")
                    .font(Typo.small)
                    .foregroundStyle(Palette.warn)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    Task { await store.upload(recording.id) }
                } label: {
                    Text("Retry")
                        .font(Typo.smallSemibold)
                        .foregroundStyle(Palette.warn)
                        .padding(.horizontal, 12)
                        .frame(height: 28)
                        .background(Palette.warn.opacity(0.16), in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressStyle())
                .accessibilityLabel("Retry sending to your Mac")
            }
        } else {
            HStack(spacing: 8) {
                when
                SyncBadge(state: recording.sync, paired: store.pairing != nil, words: true) {}
            }
        }
    }
}

/// A marked moment. Tapping it plays from there.
private struct MarkChip: View {
    let mark: SessionMark
    let play: () -> Void

    var body: some View {
        Button(action: play) {
            HStack(spacing: 6) {
                Image(systemName: "bookmark.fill").font(.caption2).foregroundStyle(Palette.accent)
                Text(Format.clock(mark.t)).font(Typo.smallMedium).monospacedDigit().foregroundStyle(Palette.primary)
                if !mark.note.isEmpty {
                    Text(mark.note).font(Typo.small).foregroundStyle(Palette.secondary).lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(Palette.fill, in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel("Mark at \(Format.spokenLength(mark.t)). Play from here")
    }
}

/// Play, and the recording's sound to drag through. What has played is lit, a pin stands at each mark, and the marks
/// sit under it as chips that jump there.
private struct Player: View {
    @Bindable var player: AudioPlayer
    let levels: [Double]
    let marks: [SessionMark]

    @State private var dragging: TimeInterval?

    private var span: TimeInterval { max(player.duration, 1) }
    private var shown: TimeInterval { dragging ?? player.position }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 12) {
                Button { player.toggle() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.callout)
                        .foregroundStyle(Palette.onAccent)
                        .frame(width: 44, height: 44)
                        .background(Palette.accent, in: Circle())
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(PressStyle())
                .padding(.top, 8)
                .accessibilityLabel(player.isPlaying ? "Pause" : "Play")

                VStack(spacing: 4) {
                    track
                    HStack {
                        Text(Format.clock(shown))
                        Spacer()
                        Text(player.isReady ? "-\(Format.clock(span - shown))" : "The audio isn't on this iPhone")
                    }
                    .font(Typo.stamp)
                    .foregroundStyle(Palette.tertiary)
                }
            }
            if !marks.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(marks.enumerated()), id: \.offset) { _, mark in
                            MarkChip(mark: mark) { player.seek(to: mark.t, play: true) }
                        }
                    }
                    .padding(.horizontal, Space.inset)
                }
                .padding(.horizontal, -Space.inset)
            }
        }
        .padding(.horizontal, Space.inset)
        .padding(.top, 8)
        .padding(.bottom, marks.isEmpty ? 14 : 6)
        .surface()
        .disabled(!player.isReady)
        .opacity(player.isReady ? 1 : 0.5)
        .sensoryFeedback(.selection, trigger: player.isPlaying)
    }

    private var track: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            // Until the audio has been read, a level row of dots stands in, so the marks still show where they are.
            let bars = levels.isEmpty ? Array(repeating: 0, count: AudioLevels.steps) : levels
            Waveform(levels: bars, marks: marks.map { min(bars.count - 1, Int($0.t / span * Double(bars.count))) },
                     played: shown / span)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { value in dragging = span * min(1, max(0, value.location.x / max(width, 1))) }
                    .onEnded { _ in
                        if let dragging { player.seek(to: dragging, play: false) }
                        dragging = nil
                    })
        }
        .frame(height: 52)
        .accessibilityElement()
        .accessibilityLabel("Position")
        .accessibilityValue(Format.spokenLength(player.position))
        .accessibilityAdjustableAction { direction in
            let step = max(5, span / 20)
            player.seek(to: player.position + (direction == .increment ? step : -step), play: false)
        }
    }
}

/// A recording's loudness, read from its audio file for the player to draw.
enum AudioLevels {
    static let steps = 120

    /// One short listen at each of `steps` points, so an hour reads as fast as a minute. Scaled so the loudest
    /// moment stands full height.
    static func read(_ url: URL) async -> [Double] {
        await Task.detached(priority: .utility) {
            guard let file = try? AVAudioFile(forReading: url), file.length > 0 else { return [] }
            let format = file.processingFormat
            let window = AVAudioFrameCount(ceil(min(Double(file.length) / Double(steps), format.sampleRate / 4)))
            guard window > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: window) else { return [] }
            var levels: [Double] = []
            for step in 0..<steps {
                file.framePosition = file.length * AVAudioFramePosition(step) / AVAudioFramePosition(steps)
                guard (try? file.read(into: buffer, frameCount: window)) != nil,
                      let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else {
                    levels.append(0)
                    continue
                }
                var sum: Float = 0
                for index in 0..<Int(buffer.frameLength) { sum += samples[index] * samples[index] }
                let decibels = 10 * log10(max(sum / Float(buffer.frameLength), 1e-9))
                levels.append(Double(min(1, max(0, (decibels + 50) / 40))))
            }
            let loudest = levels.max() ?? 0
            return loudest > 0.05 ? levels.map { $0 / loudest } : levels
        }.value
    }
}

@MainActor @Observable
final class AudioPlayer {
    private(set) var isPlaying = false
    private(set) var isReady = false
    private(set) var duration: TimeInterval = 0
    var position: TimeInterval = 0

    private var player: AVAudioPlayer?
    private var ticker: Task<Void, Never>?

    func load(_ url: URL?, fallbackDuration: TimeInterval) {
        duration = fallbackDuration
        guard let url, let loaded = try? AVAudioPlayer(contentsOf: url) else { return }
        loaded.prepareToPlay()
        player = loaded
        duration = loaded.duration
        isReady = true
    }

    func toggle() { isPlaying ? pause() : play() }

    func seek(to seconds: TimeInterval, play startPlaying: Bool) {
        guard let player else { return }
        player.currentTime = min(max(0, seconds), max(0, duration - 0.1))
        position = player.currentTime
        if startPlaying, !isPlaying { play() }
    }

    func stop() {
        pause()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func play() {
        guard let player else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
        guard player.play() else { return }
        isPlaying = true
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard let self, let player = self.player else { return }
                self.position = player.currentTime
                if !player.isPlaying {
                    self.isPlaying = false
                    if player.currentTime == 0 { self.position = 0 }
                    return
                }
            }
        }
    }

    private func pause() {
        ticker?.cancel()
        player?.pause()
        isPlaying = false
    }
}
