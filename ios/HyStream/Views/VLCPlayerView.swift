import MobileVLCKit
import SwiftUI
import UIKit

struct TrackOption: Identifiable, Hashable {
    let id: Int32
    let name: String
}

@MainActor
final class VLCPlayerController: NSObject, ObservableObject {
    @Published var isPlaying: Bool = false
    @Published var isBuffering: Bool = true
    @Published var position: Double = 0.0
    @Published var currentTimeMs: Int32 = 0
    @Published var totalDurationMs: Int32 = 0
    @Published var audioTracks: [TrackOption] = []
    @Published var subtitleTracks: [TrackOption] = []
    @Published var selectedAudioTrackId: Int32 = -1
    @Published var selectedSubtitleTrackId: Int32 = -1

    let mediaPlayer = VLCMediaPlayer()
    private var isScrubbing: Bool = false
    private var loadedURL: URL?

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

        let media = VLCMedia(url: url)
        media.addOptions([
            "network-caching": 3000,
            "file-caching": 1500,
            "http-reconnect": true,
            "avcodec-hw": "any"
        ])
        mediaPlayer.media = media
        mediaPlayer.play()
        UIApplication.shared.isIdleTimerDisabled = true
    }

    func togglePlayPause() {
        if mediaPlayer.isPlaying {
            mediaPlayer.pause()
        } else {
            mediaPlayer.play()
        }
    }

    func jumpForward(_ seconds: Int32 = 15) {
        mediaPlayer.jumpForward(seconds)
    }

    func jumpBackward(_ seconds: Int32 = 15) {
        mediaPlayer.jumpBackward(seconds)
    }

    func beginScrubbing() {
        isScrubbing = true
    }

    func endScrubbing(targetPosition: Double) {
        let clamped = min(max(targetPosition, 0.0), 0.999)
        mediaPlayer.position = Float(clamped)
        isScrubbing = false
    }

    func selectAudioTrack(_ id: Int32) {
        mediaPlayer.currentAudioTrackIndex = id
        selectedAudioTrackId = id
    }

    func selectSubtitleTrack(_ id: Int32) {
        mediaPlayer.currentVideoSubTitleIndex = id
        selectedSubtitleTrackId = id
    }

    func refreshTracks() {
        let audioNames = (mediaPlayer.audioTrackNames as? [String]) ?? []
        let audioIndexes = (mediaPlayer.audioTrackIndexes as? [NSNumber]) ?? []
        audioTracks = zip(audioIndexes, audioNames).map { TrackOption(id: $0.int32Value, name: $1) }
        selectedAudioTrackId = mediaPlayer.currentAudioTrackIndex

        let subNames = (mediaPlayer.videoSubTitlesNames as? [String]) ?? []
        let subIndexes = (mediaPlayer.videoSubTitlesIndexes as? [NSNumber]) ?? []
        subtitleTracks = zip(subIndexes, subNames).map { TrackOption(id: $0.int32Value, name: $1) }
        selectedSubtitleTrackId = mediaPlayer.currentVideoSubTitleIndex
    }

    func stop() {
        mediaPlayer.stop()
        mediaPlayer.drawable = nil
        loadedURL = nil
        UIApplication.shared.isIdleTimerDisabled = false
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
            self.isPlaying = self.mediaPlayer.isPlaying
            self.currentTimeMs = self.mediaPlayer.time.intValue
            if let len = self.mediaPlayer.media?.length.intValue, len > 0 {
                self.totalDurationMs = len
            }
            if !self.isScrubbing {
                self.position = Double(self.mediaPlayer.position)
            }
        }
    }
}

private struct VLCSurfaceView: UIViewRepresentable {
    @ObservedObject var controller: VLCPlayerController
    let streamURL: URL

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .black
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
    let stats: StreamStats?
    let onClose: () -> Void

    @StateObject private var controller = VLCPlayerController()
    @State private var showControls: Bool = true
    @State private var showTrackSheet: Bool = false
    @State private var hideControlsTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let url = URL(string: stream.streamUrl) {
                VLCSurfaceView(controller: controller, streamURL: url)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showControls.toggle()
                        }
                        if showControls {
                            scheduleControlsAutoHide()
                        }
                    }
            }

            if controller.isBuffering {
                bufferingOverlay
            }

            if showControls {
                controlsOverlay
                    .transition(.opacity)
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
            TrackSelectionSheet(controller: controller)
                .presentationDetents([.medium])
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
                    .foregroundStyle(.white.opacity(0.9))
            } else {
                Text("Đang mở luồng phát...")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.9))
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private var controlsOverlay: some View {
        VStack {
            // Top bar
            HStack(spacing: 12) {
                Button {
                    controller.stop()
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .background(.black.opacity(0.55), in: Circle())
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(stream.fileName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    if let stats {
                        Text("↓ \(HyFormat.speed(stats.downloadSpeedBps)) · \(stats.activePeers) peers (\(stats.seeders) seed) · \(String(format: "%.1f%%", stats.progressPercent))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                }

                Spacer()

                Button {
                    controller.refreshTracks()
                    showTrackSheet = true
                } label: {
                    Image(systemName: "captions.bubble")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .background(.black.opacity(0.55), in: Circle())
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)

            Spacer()

            // Center transport buttons
            HStack(spacing: 44) {
                Button {
                    controller.jumpBackward(15)
                    scheduleControlsAutoHide()
                } label: {
                    Image(systemName: "gobackward.15")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white)
                }

                Button {
                    controller.togglePlayPause()
                    scheduleControlsAutoHide()
                } label: {
                    Image(systemName: controller.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 62))
                        .foregroundStyle(.white)
                        .shadow(radius: 6)
                }

                Button {
                    controller.jumpForward(15)
                    scheduleControlsAutoHide()
                } label: {
                    Image(systemName: "goforward.15")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }

            Spacer()

            // Bottom scrubber
            VStack(spacing: 6) {
                Slider(
                    value: $controller.position,
                    in: 0...1,
                    onEditingChanged: { editing in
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

                HStack {
                    Text(HyFormat.duration(milliseconds: controller.currentTimeMs))
                    Spacer()
                    Text(HyFormat.duration(milliseconds: controller.totalDurationMs))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.white.opacity(0.85))
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 18)
        }
        .background(
            LinearGradient(
                colors: [.black.opacity(0.65), .clear, .clear, .black.opacity(0.75)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)
        )
    }

    private func scheduleControlsAutoHide() {
        hideControlsTask?.cancel()
        hideControlsTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled && controller.isPlaying {
                withAnimation(.easeInOut(duration: 0.25)) {
                    showControls = false
                }
            }
        }
    }
}

private struct TrackSelectionSheet: View {
    @ObservedObject var controller: VLCPlayerController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Phụ đề") {
                    if controller.subtitleTracks.isEmpty {
                        Text("Không có phụ đề nhúng trong video")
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

                Section("Âm thanh") {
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
            .navigationTitle("Âm thanh & Phụ đề")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Xong") { dismiss() }
                }
            }
        }
    }
}
