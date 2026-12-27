import MobileVLCKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct TrackOption: Identifiable, Hashable {
    let id: Int32
    let name: String
}

@MainActor
final class VLCPlayerController: NSObject, ObservableObject {
    @Published var isPlaying: Bool = false
    @Published var isBuffering: Bool = true
    @Published var isSeekable: Bool = true
    @Published var position: Double = 0.0
    @Published var currentTimeMs: Int32 = 0
    @Published var totalDurationMs: Int32 = 0
    @Published var playbackRate: Float = 1.0
    @Published var subtitleDelayMs: Int = 0
    @Published var activeExternalSubLabel: String?
    @Published var audioTracks: [TrackOption] = []
    @Published var subtitleTracks: [TrackOption] = []
    @Published var selectedAudioTrackId: Int32 = -1
    @Published var selectedSubtitleTrackId: Int32 = -1

    let mediaPlayer = VLCMediaPlayer()
    private var isScrubbing: Bool = false
    private var loadedURL: URL?
    private var pollTimer: Timer?

    override init() {
        super.init()
        mediaPlayer.delegate = self
    }

    func attachDrawable(_ view: UIView) {
        if mediaPlayer.drawable as? UIView !== view {
            mediaPlayer.drawable = view
        }
    }

    func loadAndPlay(url: URL) {
        guard loadedURL != url else { return }
        loadedURL = url
        isBuffering = true
        playbackRate = 1.0
        subtitleDelayMs = 0
        activeExternalSubLabel = nil

        let media = VLCMedia(url: url)
        media.addOptions([
            "network-caching": 3000,
            "file-caching": 1500,
            "http-reconnect": true,
            "avcodec-hw": "any",
            "subsdec-encoding": "UTF-8",
            "freetype-rel-fontsize": 18
        ])
        mediaPlayer.media = media
        mediaPlayer.play()
        UIApplication.shared.isIdleTimerDisabled = true
        startPollingTimer()
    }

    func togglePlayPause() {
        if mediaPlayer.isPlaying {
            mediaPlayer.pause()
            isPlaying = false
        } else {
            mediaPlayer.play()
            isPlaying = true
        }
    }

    func jumpForward(_ seconds: Int32 = 15) {
        if totalDurationMs > 0 {
            let nextMs = min(totalDurationMs - 1000, max(0, currentTimeMs + seconds * 1000))
            seekToMilliseconds(nextMs)
        } else {
            mediaPlayer.jumpForward(seconds)
        }
    }

    func jumpBackward(_ seconds: Int32 = 15) {
        if totalDurationMs > 0 {
            let nextMs = max(0, currentTimeMs - seconds * 1000)
            seekToMilliseconds(nextMs)
        } else {
            mediaPlayer.jumpBackward(seconds)
        }
    }

    func beginScrubbing() {
        isScrubbing = true
    }

    func updateScrubbing(targetPosition: Double) {
        let clamped = min(max(targetPosition, 0.0), 1.0)
        position = clamped
        if totalDurationMs > 0 {
            currentTimeMs = Int32(Double(totalDurationMs) * clamped)
        }
    }

    func endScrubbing(targetPosition: Double) {
        let clamped = min(max(targetPosition, 0.0), 0.998)
        if totalDurationMs > 0 {
            let targetMs = Int32(Double(totalDurationMs) * clamped)
            seekToMilliseconds(targetMs)
        } else {
            mediaPlayer.position = Float(clamped)
        }
        isScrubbing = false
    }

    private func seekToMilliseconds(_ ms: Int32) {
        currentTimeMs = ms
        if totalDurationMs > 0 {
            position = min(max(Double(ms) / Double(totalDurationMs), 0.0), 1.0)
        }
        isBuffering = true
        mediaPlayer.time = VLCTime(int: ms)
    }

    func setPlaybackRate(_ rate: Float) {
        playbackRate = rate
        mediaPlayer.rate = rate
    }

    func adjustSubtitleDelay(deltaMs: Int) {
        subtitleDelayMs += deltaMs
        mediaPlayer.currentVideoSubTitleDelay = subtitleDelayMs * 1000 // microseconds
    }

    func resetSubtitleDelay() {
        subtitleDelayMs = 0
        mediaPlayer.currentVideoSubTitleDelay = 0
    }

    func selectAudioTrack(_ id: Int32) {
        mediaPlayer.currentAudioTrackIndex = id
        selectedAudioTrackId = id
    }

    func selectSubtitleTrack(_ id: Int32) {
        mediaPlayer.currentVideoSubTitleIndex = id
        selectedSubtitleTrackId = id
        if id == -1 {
            activeExternalSubLabel = nil
        }
    }

    func applyExternalSubtitle(localFileURL: URL, label: String) {
        _ = mediaPlayer.addPlaybackSlave(localFileURL, type: .subtitle, enforce: true)
        activeExternalSubLabel = label
        // Refresh track list shortly after VLC registers the new slave track
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            self?.refreshTracks()
        }
    }

    func refreshTracks() {
        let audioNames = (mediaPlayer.audioTrackNames as? [String]) ?? []
        let audioIndexes = (mediaPlayer.audioTrackIndexes as? [NSNumber]) ?? []
        audioTracks = zip(audioIndexes, audioNames).map { TrackOption(id: $0.int32Value, name: $1) }
        selectedAudioTrackId = mediaPlayer.currentAudioTrackIndex

        let subNames = (mediaPlayer.videoSubTitlesNames as? [String]) ?? []
        let subIndexes = (mediaPlayer.videoSubTitlesIndexes as? [NSNumber]) ?? []
        var tracks = zip(subIndexes, subNames).map { TrackOption(id: $0.int32Value, name: $1) }
        if !tracks.contains(where: { $0.id == -1 }) {
            tracks.insert(TrackOption(id: -1, name: "Tắt phụ đề"), at: 0)
        }
        subtitleTracks = tracks
        selectedSubtitleTrackId = mediaPlayer.currentVideoSubTitleIndex
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        mediaPlayer.stop()
        mediaPlayer.drawable = nil
        loadedURL = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func startPollingTimer() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncPlaybackMetrics()
            }
        }
    }

    private func syncPlaybackMetrics() {
        let state = mediaPlayer.state
        isPlaying = mediaPlayer.isPlaying
        isSeekable = mediaPlayer.isSeekable

        if state == .playing {
            isBuffering = false
        }

        let nowMs = max(0, mediaPlayer.time.intValue)
        let mediaLenMs = mediaPlayer.media?.length.intValue ?? 0
        let remainingMs = abs(mediaPlayer.remainingTime?.intValue ?? 0)
        let computedTotal = mediaLenMs > 0 ? mediaLenMs : (nowMs + remainingMs)

        if computedTotal > 0 {
            totalDurationMs = computedTotal
        }

        if !isScrubbing {
            currentTimeMs = nowMs
            if totalDurationMs > 0 {
                position = min(max(Double(nowMs) / Double(totalDurationMs), 0.0), 1.0)
            } else {
                let rawPos = Double(mediaPlayer.position)
                if rawPos.isFinite && rawPos >= 0 && rawPos <= 1 {
                    position = rawPos
                }
            }
        }

        // Refresh tracks periodically until tracks are discovered
        if audioTracks.isEmpty || subtitleTracks.count <= 1 {
            refreshTracks()
        }
    }
}

extension VLCPlayerController: VLCMediaPlayerDelegate {
    nonisolated func mediaPlayerStateChanged(_ aNotification: Notification) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let state = self.mediaPlayer.state
            self.isPlaying = self.mediaPlayer.isPlaying
            switch state {
            case .opening, .buffering:
                self.isBuffering = true
            case .playing:
                self.isBuffering = false
                self.syncPlaybackMetrics()
                self.refreshTracks()
            case .paused, .stopped, .ended, .error:
                self.isBuffering = false
            case .esAdded:
                self.refreshTracks()
            @unknown default:
                break
            }
        }
    }

    nonisolated func mediaPlayerTimeChanged(_ aNotification: Notification) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isBuffering = false
            self.syncPlaybackMetrics()
        }
    }
}

private struct VLCSurfaceView: UIViewRepresentable {
    @ObservedObject var controller: VLCPlayerController
    let streamURL: URL

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false // Never swallow SwiftUI touch/tap gestures
        controller.attachDrawable(view)
        controller.loadAndPlay(url: streamURL)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        controller.attachDrawable(uiView)
        controller.loadAndPlay(url: streamURL)
    }
}

struct VLCPlayerScreen: View {
    let stream: StreamHandle
    let imdbId: String?
    let torrentSubtitles: [SubtitleFileInfo]
    let preferredSubLang: String
    let stats: StreamStats?
    let fetchTorrentFileURL: (UInt64, UInt32) async throws -> URL
    let onClose: () -> Void

    @StateObject private var controller = VLCPlayerController()
    @State private var showControls: Bool = true
    @State private var isLocked: Bool = false
    @State private var zoomToFill: Bool = false
    @State private var isDraggingScrubber: Bool = false
    @State private var showTrackSheet: Bool = false
    @State private var seekFlashText: String?
    @State private var hideControlsTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // 1. Video rendering layer (non-interactive so gestures always work)
            if let url = URL(string: stream.streamUrl) {
                VLCSurfaceView(controller: controller, streamURL: url)
                    .scaleEffect(zoomToFill ? 1.18 : 1.0)
                    .animation(.easeInOut(duration: 0.2), value: zoomToFill)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }

            // 2. Fullscreen reliable touch & double-tap seek layer
            GeometryReader { geo in
                HStack(spacing: 0) {
                    Color.black.opacity(0.001)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            guard !isLocked else { return }
                            controller.jumpBackward(15)
                            flashSeek("-15s")
                        }
                        .onTapGesture(count: 1) {
                            toggleControls()
                        }

                    Color.black.opacity(0.001)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            guard !isLocked else { return }
                            controller.jumpForward(15)
                            flashSeek("+15s")
                        }
                        .onTapGesture(count: 1) {
                            toggleControls()
                        }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .ignoresSafeArea()

            // 3. Double-tap / Scrub floating preview badge
            if let flash = seekFlashText {
                Text(flash)
                    .font(.title2.bold().monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .background(.black.opacity(0.72), in: Capsule())
                    .allowsHitTesting(false)
            } else if isDraggingScrubber {
                Text("\(HyFormat.duration(milliseconds: controller.currentTimeMs)) / \(HyFormat.duration(milliseconds: controller.totalDurationMs))")
                    .font(.title3.bold().monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(.black.opacity(0.75), in: Capsule())
                    .allowsHitTesting(false)
            } else if controller.isBuffering {
                bufferingOverlay
                    .allowsHitTesting(false)
            }

            // 4. Controls Overlay
            if showControls {
                if isLocked {
                    lockedOverlay
                        .transition(.opacity)
                } else {
                    controlsOverlay
                        .transition(.opacity)
                }
            }
        }
        .statusBarHidden(!showControls)
        .onAppear {
            scheduleControlsAutoHide()
        }
        .onDisappear {
            hideControlsTask?.cancel()
            controller.stop()
        }
        .sheet(isPresented: $showTrackSheet) {
            SubtitlesAndTracksSheet(
                controller: controller,
                stream: stream,
                imdbId: imdbId,
                torrentSubtitles: torrentSubtitles,
                preferredSubLang: preferredSubLang,
                fetchTorrentFileURL: fetchTorrentFileURL
            )
            .presentationDetents([.large, .medium])
        }
    }

    private var lockedOverlay: some View {
        VStack {
            HStack {
                Button {
                    isLocked = false
                    scheduleControlsAutoHide()
                } label: {
                    Label("Mở khóa", systemImage: "lock.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(.black.opacity(0.65), in: Capsule())
                }
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            Spacer()
        }
    }

    private var bufferingOverlay: some View {
        VStack(spacing: 10) {
            ProgressView()
                .progressViewStyle(.circular)
                .tint(.white)
                .scaleEffect(1.3)

            if let stats {
                Text("Đang đệm... ↓ \(HyFormat.speed(stats.downloadSpeedBps)) · \(stats.activePeers) peers")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.95))
            } else {
                Text("Đang mở luồng phát...")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.95))
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 14))
    }

    private var controlsOverlay: some View {
        VStack(spacing: 0) {
            // Top bar
            HStack(spacing: 10) {
                Button {
                    controller.stop()
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .background(.black.opacity(0.58), in: Circle())
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(stream.fileName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    if let stats {
                        Text("↓ \(HyFormat.speed(stats.downloadSpeedBps)) · \(stats.activePeers) peers (\(stats.seeders) seed) · \(String(format: "%.1f%%", stats.progressPercent))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.78))
                            .lineLimit(1)
                    }
                }

                Spacer()

                // Lock screen
                Button {
                    isLocked = true
                } label: {
                    Image(systemName: "lock.open")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(.black.opacity(0.58), in: Circle())
                }

                // Aspect Fit / Fill
                Button {
                    zoomToFill.toggle()
                    scheduleControlsAutoHide()
                } label: {
                    Image(systemName: zoomToFill ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(.black.opacity(0.58), in: Circle())
                }

                // Playback Speed menu
                Menu {
                    ForEach([Float(0.75), 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                        Button {
                            controller.setPlaybackRate(rate)
                            scheduleControlsAutoHide()
                        } label: {
                            HStack {
                                Text(String(format: "%.2gx", rate))
                                if abs(controller.playbackRate - rate) < 0.01 {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Text(String(format: "%.2gx", controller.playbackRate))
                        .font(.caption.bold().monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .frame(height: 36)
                        .background(.black.opacity(0.58), in: Capsule())
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)

            Spacer()

            // Center transport controls
            HStack(spacing: 48) {
                Button {
                    controller.jumpBackward(15)
                    flashSeek("-15s")
                    scheduleControlsAutoHide()
                } label: {
                    Image(systemName: "gobackward.15")
                        .font(.system(size: 32, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 54, height: 54)
                        .background(.black.opacity(0.42), in: Circle())
                }

                Button {
                    controller.togglePlayPause()
                    scheduleControlsAutoHide()
                } label: {
                    Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 34, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 72, height: 72)
                        .background(.black.opacity(0.58), in: Circle())
                        .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 1))
                }

                Button {
                    controller.jumpForward(15)
                    flashSeek("+15s")
                    scheduleControlsAutoHide()
                } label: {
                    Image(systemName: "goforward.15")
                        .font(.system(size: 32, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 54, height: 54)
                        .background(.black.opacity(0.42), in: Circle())
                }
            }

            Spacer()

            // Bottom scrubber + Subtitles/Audio bar
            VStack(spacing: 8) {
                Slider(
                    value: Binding(
                        get: { controller.position },
                        set: { newValue in
                            controller.updateScrubbing(targetPosition: newValue)
                        }
                    ),
                    in: 0...1,
                    onEditingChanged: { editing in
                        isDraggingScrubber = editing
                        if editing {
                            hideControlsTask?.cancel()
                            controller.beginScrubbing()
                        } else {
                            controller.endScrubbing(targetPosition: controller.position)
                            scheduleControlsAutoHide()
                        }
                    }
                )
                .tint(.accentColor)

                HStack(spacing: 12) {
                    Text(HyFormat.duration(milliseconds: controller.currentTimeMs))
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.white)

                    Text("/")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.5))

                    Text(controller.totalDurationMs > 0 ? HyFormat.duration(milliseconds: controller.totalDurationMs) : "--:--")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))

                    Spacer()

                    Button {
                        hideControlsTask?.cancel()
                        controller.refreshTracks()
                        showTrackSheet = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "captions.bubble.fill")
                            Text(controller.activeExternalSubLabel != nil ? "Phụ đề ✓" : "Phụ đề & Âm thanh")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.accentColor.opacity(0.85), in: Capsule())
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 20)
            .padding(.top, 10)
        }
        .background(
            LinearGradient(
                colors: [.black.opacity(0.72), .clear, .clear, .black.opacity(0.82)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)
        )
    }

    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.2)) {
            showControls.toggle()
        }
        if showControls {
            scheduleControlsAutoHide()
        }
    }

    private func flashSeek(_ text: String) {
        seekFlashText = text
        Task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            if seekFlashText == text {
                seekFlashText = nil
            }
        }
    }

    private func scheduleControlsAutoHide() {
        hideControlsTask?.cancel()
        hideControlsTask = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if !Task.isCancelled && controller.isPlaying && !isDraggingScrubber && !showTrackSheet {
                withAnimation(.easeInOut(duration: 0.25)) {
                    showControls = false
                }
            }
        }
    }
}

// MARK: - Subtitles (OpenSubtitles + Torrent + Files + Embedded) & Audio Sheet

private struct SubtitlesAndTracksSheet: View {
    @ObservedObject var controller: VLCPlayerController
    let stream: StreamHandle
    let imdbId: String?
    let torrentSubtitles: [SubtitleFileInfo]
    let preferredSubLang: String
    let fetchTorrentFileURL: (UInt64, UInt32) async throws -> URL

    @Environment(\.dismiss) private var dismiss

    @State private var searchQuery: String = ""
    @State private var langFilter: String = "all" // all | vie | eng
    @State private var openSubResults: [OpenSubtitleItem] = []
    @State private var isSearchingOpenSub: Bool = false
    @State private var isDownloadingSub: Bool = false
    @State private var subStatusMessage: String?
    @State private var showFileImporter: Bool = false
    @State private var resolvedImdb: String?

    private var filteredOpenSubs: [OpenSubtitleItem] {
        switch langFilter {
        case "vie":
            return openSubResults.filter { $0.langCode == "vie" || $0.langCode == "vi" }
        case "eng":
            return openSubResults.filter { $0.langCode == "eng" || $0.langCode == "en" }
        default:
            return openSubResults
        }
    }

    var body: some View {
        NavigationStack {
            List {
                // Status / Delay controls
                Section("Đồng bộ phụ đề") {
                    HStack {
                        Text("Độ trễ phụ đề")
                        Spacer()
                        Button("-0.5s") { controller.adjustSubtitleDelay(deltaMs: -500) }
                            .buttonStyle(.bordered)
                        Text(String(format: "%+.1fs", Double(controller.subtitleDelayMs) / 1000.0))
                            .font(.footnote.monospacedDigit().weight(.semibold))
                            .frame(minWidth: 52)
                        Button("+0.5s") { controller.adjustSubtitleDelay(deltaMs: 500) }
                            .buttonStyle(.bordered)
                    }

                    if let active = controller.activeExternalSubLabel {
                        HStack {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Text("Đang dùng: \(active)")
                                .font(.caption)
                                .lineLimit(1)
                        }
                    }

                    if let msg = subStatusMessage {
                        Text(msg)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                // OpenSubtitles Search
                Section {
                    HStack(spacing: 8) {
                        TextField("Nhập tên phim hoặc mã IMDb (tt...)", text: $searchQuery)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onSubmit {
                                Task { await runOpenSubSearch() }
                            }
                        Button {
                            Task { await runOpenSubSearch() }
                        } label: {
                            if isSearchingOpenSub {
                                ProgressView()
                            } else {
                                Image(systemName: "magnifyingglass")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isSearchingOpenSub || searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    Picker("Ngôn ngữ", selection: $langFilter) {
                        Text("Tất cả").tag("all")
                        Text("Tiếng Việt").tag("vie")
                        Text("English").tag("eng")
                    }
                    .pickerStyle(.segmented)

                    if isSearchingOpenSub {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Đang tìm phụ đề trên OpenSubtitles...")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if filteredOpenSubs.isEmpty {
                        Text("Chưa có kết quả. Hãy thử nhập tên tiếng Anh của phim rồi bấm tìm.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(filteredOpenSubs.prefix(25)) { item in
                            Button {
                                Task { await downloadAndApplyOpenSub(item) }
                            } label: {
                                HStack(spacing: 10) {
                                    Text(item.langDisplay)
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(
                                            (item.langCode == "vie" ? Color.green : Color.accentColor).opacity(0.2),
                                            in: Capsule()
                                        )
                                        .foregroundStyle(item.langCode == "vie" ? Color.green : Color.accentColor)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.fileName)
                                            .font(.caption)
                                            .foregroundStyle(.primary)
                                            .lineLimit(2)
                                        if let fmt = item.releaseFormat, !fmt.isEmpty {
                                            Text(fmt)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    if isDownloadingSub {
                                        ProgressView()
                                    } else {
                                        Image(systemName: "arrow.down.circle")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                            }
                            .disabled(isDownloadingSub)
                        }
                    }
                } header: {
                    HStack {
                        Text("OpenSubtitles (Miễn phí)")
                        if let resolvedImdb {
                            Spacer()
                            Text(resolvedImdb)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                // Torrent-bundled subtitles & local Files import
                Section("Phụ đề trong Torrent & Tệp iPhone") {
                    ForEach(torrentSubtitles) { sub in
                        Button {
                            Task { await applyTorrentSubtitle(sub) }
                        } label: {
                            HStack {
                                Image(systemName: "doc.text")
                                    .foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading) {
                                    Text(sub.name)
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(HyFormat.bytes(sub.sizeBytes))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "plus.circle")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .disabled(isDownloadingSub)
                    }

                    Button {
                        showFileImporter = true
                    } label: {
                        Label("Chọn file .srt / .ass từ ứng dụng Tệp", systemImage: "folder.badge.plus")
                    }
                }

                // Embedded subtitles
                Section("Phụ đề nhúng trong video") {
                    if controller.subtitleTracks.isEmpty {
                        Text("Không có phụ đề nhúng")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(controller.subtitleTracks) { track in
                            Button {
                                controller.selectSubtitleTrack(track.id)
                            } label: {
                                HStack {
                                    Text(track.name)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    if controller.selectedSubtitleTrackId == track.id {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(.tint)
                                    }
                                }
                            }
                        }
                    }
                }

                // Audio tracks
                Section("Âm thanh (Audio Tracks)") {
                    if controller.audioTracks.isEmpty {
                        Text("Mặc định")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(controller.audioTracks) { track in
                            Button {
                                controller.selectAudioTrack(track.id)
                            } label: {
                                HStack {
                                    Text(track.name)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    if controller.selectedAudioTrackId == track.id {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(.tint)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Phụ đề & Âm thanh")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Xong") { dismiss() }
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.plainText, .data],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let picked = urls.first {
                    importLocalSubtitle(picked)
                }
            }
            .task {
                if searchQuery.isEmpty {
                    let parsed = OpenSubtitlesService.shared.parseFilename(stream.fileName)
                    searchQuery = imdbId ?? parsed.title
                    await runOpenSubSearch(parsedHint: parsed)
                }
            }
        }
    }

    private func runOpenSubSearch(parsedHint: ParsedMediaQuery? = nil) async {
        isSearchingOpenSub = true
        subStatusMessage = nil
        defer { isSearchingOpenSub = false }

        let parsed = parsedHint ?? OpenSubtitlesService.shared.parseFilename(searchQuery)
        let targetImdb: String?
        if searchQuery.lowercased().hasPrefix("tt") {
            targetImdb = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        } else if let imdbId, searchQuery == imdbId {
            targetImdb = imdbId
        } else {
            targetImdb = await OpenSubtitlesService.shared.resolveImdbId(title: searchQuery, isSeries: parsed.isSeries)
        }

        resolvedImdb = targetImdb
        guard let targetImdb else {
            openSubResults = []
            subStatusMessage = "Không tìm thấy mã IMDb cho \"\(searchQuery)\". Hãy thử gõ tên tiếng Anh ngắn gọn hơn."
            return
        }

        do {
            openSubResults = try await OpenSubtitlesService.shared.fetchSubtitles(
                imdbId: targetImdb,
                season: parsed.season,
                episode: parsed.episode,
                preferredLang: preferredSubLang
            )
            if openSubResults.isEmpty {
                subStatusMessage = "OpenSubtitles không có phụ đề cho \(targetImdb)."
            }
        } catch {
            subStatusMessage = "Lỗi tải OpenSubtitles: \(error.localizedDescription)"
        }
    }

    private func downloadAndApplyOpenSub(_ item: OpenSubtitleItem) async {
        isDownloadingSub = true
        subStatusMessage = "Đang tải \(item.fileName)..."
        defer { isDownloadingSub = false }

        do {
            let localURL = try await OpenSubtitlesService.shared.downloadSubtitleToTempFile(
                url: item.url,
                suggestedName: item.fileName
            )
            controller.applyExternalSubtitle(localFileURL: localURL, label: "[\(item.langDisplay)] \(item.fileName)")
            subStatusMessage = "Đã nạp phụ đề thành công!"
            dismiss()
        } catch {
            subStatusMessage = "Không tải được phụ đề: \(error.localizedDescription)"
        }
    }

    private func applyTorrentSubtitle(_ sub: SubtitleFileInfo) async {
        isDownloadingSub = true
        subStatusMessage = "Đang tải phụ đề từ torrent..."
        defer { isDownloadingSub = false }

        do {
            let loopbackURL = try await fetchTorrentFileURL(stream.torrentId, sub.fileIndex)
            let localURL = try await OpenSubtitlesService.shared.downloadSubtitleToTempFile(
                url: loopbackURL,
                suggestedName: sub.name
            )
            controller.applyExternalSubtitle(localFileURL: localURL, label: sub.name)
            subStatusMessage = "Đã nạp \(sub.name)"
            dismiss()
        } catch {
            subStatusMessage = "Chưa tải được file phụ đề từ torrent: \(error.localizedDescription)"
        }
    }

    private func importLocalSubtitle(_ pickedURL: URL) {
        let granted = pickedURL.startAccessingSecurityScopedResource()
        defer { if granted { pickedURL.stopAccessingSecurityScopedResource() } }
        do {
            let ext = pickedURL.pathExtension.isEmpty ? "srt" : pickedURL.pathExtension
            let tempCopy = FileManager.default.temporaryDirectory
                .appendingPathComponent("hystream-local-sub-\(UUID().uuidString).\(ext)")
            let data = try Data(contentsOf: pickedURL)
            try data.write(to: tempCopy, options: .atomic)
            controller.applyExternalSubtitle(localFileURL: tempCopy, label: pickedURL.lastPathComponent)
            dismiss()
        } catch {
            subStatusMessage = "Không đọc được file phụ đề: \(error.localizedDescription)"
        }
    }
}
