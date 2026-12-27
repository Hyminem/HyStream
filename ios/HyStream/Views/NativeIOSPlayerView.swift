import AVFoundation
import AVKit
import MediaAccessibility
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum PlayerEnginePreference: String, Codable, CaseIterable, Identifiable {
    case auto = "auto"
    case nativeIOS = "native"
    case vlcKit = "vlc"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return "Tự động (iOS gốc cho MP4/MOV, VLC cho MKV)"
        case .nativeIOS: return "Trình phát iOS gốc (AVPlayer)"
        case .vlcKit: return "MobileVLCKit (mọi định dạng)"
        }
    }
}

/// Automatically selects Native iOS AVPlayerViewController or MobileVLCKit based on preference & container,
/// and falls back cleanly to MobileVLCKit if AVPlayer cannot decode a codec/container.
struct PlayerRouterScreen: View {
    let stream: StreamHandle
    let imdbId: String?
    let torrentSubtitles: [SubtitleFileInfo]
    let preferredSubLang: String
    let enginePreference: PlayerEnginePreference
    let stats: StreamStats?
    let fetchTorrentFileURL: (UInt64, UInt32) async throws -> URL
    let onClose: () -> Void

    @State private var useVLCFallback: Bool = false

    private var shouldUseNativeIOS: Bool {
        if useVLCFallback { return false }
        switch enginePreference {
        case .nativeIOS:
            return true
        case .vlcKit:
            return false
        case .auto:
            let ext = (stream.fileName as NSString).pathExtension.lowercased()
            return ["mp4", "m4v", "mov"].contains(ext)
        }
    }

    var body: some View {
        if shouldUseNativeIOS {
            NativeIOSPlayerScreen(
                stream: stream,
                imdbId: imdbId,
                torrentSubtitles: torrentSubtitles,
                preferredSubLang: preferredSubLang,
                stats: stats,
                fetchTorrentFileURL: fetchTorrentFileURL,
                onSwitchToVLC: { useVLCFallback = true },
                onClose: onClose
            )
        } else {
            VLCPlayerScreen(
                stream: stream,
                imdbId: imdbId,
                torrentSubtitles: torrentSubtitles,
                preferredSubLang: preferredSubLang,
                stats: stats,
                fetchTorrentFileURL: fetchTorrentFileURL,
                onClose: onClose
            )
        }
    }
}

// MARK: - Native iOS AVPlayerViewController Controller

@MainActor
final class NativePlayerController: ObservableObject {
    @Published var subtitleCues: [SubtitleCue] = []
    @Published var subtitleDelayMs: Int = 0
    @Published var activeSubtitleLabel: String?
    @Published var activeCaptionText: String?
    @Published var playbackFailed: Bool = false
    @Published var failureMessage: String?

    let player: AVPlayer
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var styleNotificationObserver: NSObjectProtocol?
    private weak var subtitleLabel: CaptionPaddingLabel?
    private var currentStyle: SystemCaptionStyle = .current()

    init(url: URL) {
        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 12
        self.player = AVPlayer(playerItem: item)
        self.player.automaticallyWaitsToMinimizeStalling = true

        setupObservers(for: item)
        self.player.play()
        UIApplication.shared.isIdleTimerDisabled = true
    }

    func attachCaptionLabel(_ label: CaptionPaddingLabel) {
        self.subtitleLabel = label
        renderCaption(text: activeCaptionText)
    }

    func loadExternalSubtitle(localFileURL: URL, label: String) {
        let parsed = SubtitleParser.parse(contentsOf: localFileURL)
        subtitleCues = parsed
        activeSubtitleLabel = parsed.isEmpty ? nil : label
        updateCaptionAtCurrentTime()
    }

    func clearExternalSubtitle() {
        subtitleCues = []
        activeSubtitleLabel = nil
        activeCaptionText = nil
        renderCaption(text: nil)
    }

    func adjustSubtitleDelay(deltaMs: Int) {
        subtitleDelayMs += deltaMs
        updateCaptionAtCurrentTime()
    }

    func resetSubtitleDelay() {
        subtitleDelayMs = 0
        updateCaptionAtCurrentTime()
    }

    func cleanup() {
        if let observer = timeObserver {
            player.removeTimeObserver(observer)
            timeObserver = nil
        }
        statusObservation?.invalidate()
        statusObservation = nil
        if let styleObs = styleNotificationObserver {
            NotificationCenter.default.removeObserver(styleObs)
            styleNotificationObserver = nil
        }
        player.pause()
        player.replaceCurrentItem(with: nil)
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func setupObservers(for item: AVPlayerItem) {
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if observedItem.status == .failed {
                    self.failureMessage = observedItem.error?.localizedDescription ?? "Định dạng không được AVPlayer hỗ trợ."
                    self.playbackFailed = true
                }
            }
        }

        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard !self.subtitleCues.isEmpty else { return }
                let secs = CMTimeGetSeconds(time)
                guard secs.isFinite && secs >= 0 else { return }
                let nowMs = Int(secs * 1000.0)
                let nextText = SubtitleParser.activeText(in: self.subtitleCues, atMs: nowMs, delayMs: self.subtitleDelayMs)
                if nextText != self.activeCaptionText {
                    self.activeCaptionText = nextText
                    self.renderCaption(text: nextText)
                }
            }
        }

        let notifName = Notification.Name(rawValue: kMACaptionAppearanceSettingsChangedNotification as String)
        styleNotificationObserver = NotificationCenter.default.addObserver(
            forName: notifName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.currentStyle = .current()
                self.renderCaption(text: self.activeCaptionText)
            }
        }
    }

    private func updateCaptionAtCurrentTime() {
        let secs = CMTimeGetSeconds(player.currentTime())
        guard secs.isFinite && secs >= 0 else { return }
        let nowMs = Int(secs * 1000.0)
        let nextText = SubtitleParser.activeText(in: subtitleCues, atMs: nowMs, delayMs: subtitleDelayMs)
        activeCaptionText = nextText
        renderCaption(text: nextText)
    }

    private func renderCaption(text: String?) {
        guard let label = subtitleLabel else { return }
        guard let text, !text.isEmpty else {
            label.isHidden = true
            label.attributedText = nil
            return
        }
        label.isHidden = false
        label.backgroundColor = currentStyle.backgroundColor
        label.attributedText = currentStyle.attributedString(for: text)
    }
}

final class CaptionPaddingLabel: UILabel {
    var textInsets = UIEdgeInsets(top: 5, left: 10, bottom: 5, right: 10)

    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.inset(by: textInsets))
    }

    override var intrinsicContentSize: CGSize {
        let base = super.intrinsicContentSize
        return CGSize(
            width: base.width + textInsets.left + textInsets.right,
            height: base.height + textInsets.top + textInsets.bottom
        )
    }
}

private struct NativeAVPlayerViewControllerRepresentable: UIViewControllerRepresentable {
    @ObservedObject var controller: NativePlayerController

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = controller.player
        vc.showsPlaybackControls = true
        vc.allowsPictureInPicturePlayback = true
        vc.canStartPictureInPictureAutomaticallyFromInline = true
        vc.updatesNowPlayingInfoCenter = true
        vc.speeds = AVPlaybackSpeed.systemDefaultSpeeds
        vc.allowedSubtitleOptionLanguages = nil

        if let overlay = vc.contentOverlayView {
            let label = CaptionPaddingLabel()
            label.translatesAutoresizingMaskIntoConstraints = false
            label.numberOfLines = 0
            label.textAlignment = .center
            label.layer.cornerRadius = 6
            label.clipsToBounds = true
            label.isHidden = true
            label.isUserInteractionEnabled = false

            overlay.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
                label.leadingAnchor.constraint(greaterThanOrEqualTo: overlay.safeAreaLayoutGuide.leadingAnchor, constant: 20),
                label.trailingAnchor.constraint(lessThanOrEqualTo: overlay.safeAreaLayoutGuide.trailingAnchor, constant: -20),
                label.bottomAnchor.constraint(equalTo: overlay.safeAreaLayoutGuide.bottomAnchor, constant: -26)
            ])
            controller.attachCaptionLabel(label)
        }

        return vc
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== controller.player {
            uiViewController.player = controller.player
        }
    }
}

// MARK: - Native iOS Player Screen

struct NativeIOSPlayerScreen: View {
    let stream: StreamHandle
    let imdbId: String?
    let torrentSubtitles: [SubtitleFileInfo]
    let preferredSubLang: String
    let stats: StreamStats?
    let fetchTorrentFileURL: (UInt64, UInt32) async throws -> URL
    let onSwitchToVLC: () -> Void
    let onClose: () -> Void

    @StateObject private var controller: NativePlayerController
    @State private var showSubtitleSheet: Bool = false

    init(
        stream: StreamHandle,
        imdbId: String?,
        torrentSubtitles: [SubtitleFileInfo],
        preferredSubLang: String,
        stats: StreamStats?,
        fetchTorrentFileURL: @escaping (UInt64, UInt32) async throws -> URL,
        onSwitchToVLC: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.stream = stream
        self.imdbId = imdbId
        self.torrentSubtitles = torrentSubtitles
        self.preferredSubLang = preferredSubLang
        self.stats = stats
        self.fetchTorrentFileURL = fetchTorrentFileURL
        self.onSwitchToVLC = onSwitchToVLC
        self.onClose = onClose
        let url = URL(string: stream.streamUrl) ?? URL(string: "http://127.0.0.1")!
        _controller = StateObject(wrappedValue: NativePlayerController(url: url))
    }

    var body: some View {
        VStack(spacing: 0) {
            // Compact non-intrusive top utility bar above Apple's native AVPlayerViewController
            HStack(spacing: 10) {
                Button {
                    controller.cleanup()
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(.white.opacity(0.14), in: Circle())
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(stream.fileName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    if let stats {
                        Text("iOS Native · ↓ \(HyFormat.speed(stats.downloadSpeedBps)) · \(stats.activePeers) peers · \(String(format: "%.1f%%", stats.progressPercent))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.7))
                            .lineLimit(1)
                    } else {
                        Text("iOS Native Player (PiP & AirPlay)")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }

                Spacer()

                Button {
                    showSubtitleSheet = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "captions.bubble.fill")
                        Text(controller.activeSubtitleLabel != nil ? "Sub ✓" : "Sub")
                            .font(.caption.bold())
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color.accentColor, in: Capsule())
                }

                Button {
                    controller.cleanup()
                    onSwitchToVLC()
                } label: {
                    Text("VLC")
                        .font(.caption2.bold())
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 7)
                        .background(.white.opacity(0.14), in: Capsule())
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.black)

            // Full Apple Native AVPlayerViewController (native seek, PiP, AirPlay, native CC)
            NativeAVPlayerViewControllerRepresentable(controller: controller)
                .ignoresSafeArea(edges: .bottom)
        }
        .background(Color.black.ignoresSafeArea())
        .onChange(of: controller.playbackFailed) { failed in
            if failed {
                // Seamless automatic fallback to MobileVLCKit if AVPlayer can't decode the stream
                controller.cleanup()
                onSwitchToVLC()
            }
        }
        .onDisappear {
            controller.cleanup()
        }
        .sheet(isPresented: $showSubtitleSheet) {
            NativeOpenSubtitlesSheet(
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
}

// MARK: - Native Player Subtitles Sheet (OpenSubtitles + Torrent + Files + iOS Caption Settings)

private struct NativeOpenSubtitlesSheet: View {
    @ObservedObject var controller: NativePlayerController
    let stream: StreamHandle
    let imdbId: String?
    let torrentSubtitles: [SubtitleFileInfo]
    let preferredSubLang: String
    let fetchTorrentFileURL: (UInt64, UInt32) async throws -> URL

    @Environment(\.dismiss) private var dismiss

    @State private var searchQuery: String = ""
    @State private var langFilter: String = "all"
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
                Section {
                    if let active = controller.activeSubtitleLabel {
                        HStack {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Text("Đang dùng: \(active)")
                                .font(.caption)
                                .lineLimit(1)
                            Spacer()
                            Button("Tắt") {
                                controller.clearExternalSubtitle()
                            }
                            .font(.caption.bold())
                            .foregroundStyle(.red)
                        }
                    }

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

                    if let msg = subStatusMessage {
                        Text(msg)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Kiểu phụ đề hệ thống iOS")
                } footer: {
                    Text("Phụ đề ngoài tự động dùng đúng font, cỡ chữ, màu nền từ Cài đặt iPhone -> Trợ năng -> Phụ đề & Chú thích. Phụ đề nhúng trong MP4 có thể chọn trực tiếp ngay trên nút CC của trình phát iOS.")
                }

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
                        Label("Chọn file .srt / .vtt từ ứng dụng Tệp", systemImage: "folder.badge.plus")
                    }
                }
            }
            .navigationTitle("Phụ đề (iOS Native)")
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
            subStatusMessage = "Không tìm thấy mã IMDb cho \"\(searchQuery)\"."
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
            controller.loadExternalSubtitle(localFileURL: localURL, label: "[\(item.langDisplay)] \(item.fileName)")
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
            controller.loadExternalSubtitle(localFileURL: localURL, label: sub.name)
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
            controller.loadExternalSubtitle(localFileURL: tempCopy, label: pickedURL.lastPathComponent)
            dismiss()
        } catch {
            subStatusMessage = "Không đọc được file phụ đề: \(error.localizedDescription)"
        }
    }
}
