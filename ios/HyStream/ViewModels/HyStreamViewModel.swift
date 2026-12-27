import AVFoundation
import Foundation
import SwiftUI
import UIKit

@MainActor
final class HyStreamViewModel: ObservableObject {
    @Published var magnetInput: String = ""
    @Published var isEngineReady: Bool = false
    @Published var localPort: UInt16 = 0
    @Published var isResolving: Bool = false
    @Published var statusMessage: String = ""
    @Published var errorMessage: String?

    @Published var resolvedTorrent: ResolvedTorrent?
    @Published var showFilePicker: Bool = false
    @Published var activeStream: StreamHandle?
    @Published var activeImdbId: String?
    @Published var activeTorrentSubtitles: [SubtitleFileInfo] = []
    @Published var streamStats: StreamStats?

    @Published var autoPlayLargest: Bool = true
    @Published var maxPeers: Double = 50
    @Published var preferredSubtitleLang: String = "vie"
    @Published var playerEnginePreference: PlayerEnginePreference = .auto
    @Published var providerConfig: CustomProviderConfig = CustomProviderConfig()
    @Published var recents: [RecentMagnet] = []

    private var client: HyStreamClient?
    private var resolveTask: Task<Void, Never>?
    private var statsTask: Task<Void, Never>?
    private var pendingMagnetURL: String?

    private let recentsKey = "hystream.recent_magnets.v1"
    private let providerConfigKey = "hystream.provider_config.v1"
    private let preferredSubLangKey = "hystream.preferred_sub_lang.v1"
    private let playerEngineKey = "hystream.player_engine.v1"

    init() {
        loadPreferences()
        loadRecents()
        Task {
            await initializeEngine()
        }
    }

    func initializeEngine() async {
        guard client == nil else { return }
        do {
            let cacheURL = try prepareCacheDirectory()
            let config = EngineConfig(
                cacheDir: cacheURL.path,
                maxPeersPerTorrent: UInt32(maxPeers),
                enableDht: true,
                disableLsd: true
            )
            let created = try await createHystreamClient(config: config)
            self.client = created
            self.localPort = await created.localPort()
            self.isEngineReady = true
            self.errorMessage = nil

            if let pending = pendingMagnetURL {
                pendingMagnetURL = nil
                openMagnet(pending)
            }
        } catch {
            self.errorMessage = HyFormat.errorMessage(error)
        }
    }

    func handleIncomingURL(_ url: URL) {
        let raw = url.absoluteString
        guard isValidMagnet(input: raw) else { return }
        magnetInput = raw
        if isEngineReady {
            openMagnet(raw)
        } else {
            pendingMagnetURL = raw
        }
    }

    func pasteAndWatch(imdbId: String? = nil) {
        guard let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !clip.isEmpty
        else {
            errorMessage = "Clipboard đang trống. Hãy sao chép một link magnet trước."
            return
        }
        magnetInput = clip
        openMagnet(clip, imdbId: imdbId)
    }

    func openMagnet(_ rawInput: String, imdbId: String? = nil) {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidMagnet(input: trimmed) else {
            errorMessage = "Link cần bắt đầu bằng magnet:?xt=urn:btih:... hoặc mã infohash 40 ký tự."
            return
        }

        guard let client else {
            pendingMagnetURL = trimmed
            Task { await initializeEngine() }
            return
        }

        cancelResolve()
        errorMessage = nil
        isResolving = true
        activeImdbId = imdbId
        statusMessage = "Đang kết nối DHT & tải metadata..."

        resolveTask = Task { [weak self] in
            guard let self else { return }
            do {
                if let existing = self.activeStream {
                    try? await client.stopAndCleanup(torrentId: existing.torrentId)
                    self.activeStream = nil
                    self.stopStatsPolling()
                }

                let resolved = try await client.resolveMagnet(magnetUri: trimmed, timeoutSecs: 45)
                if Task.isCancelled { return }

                self.resolvedTorrent = resolved
                self.activeTorrentSubtitles = resolved.subtitleFiles
                self.saveRecent(title: resolved.name, infoHash: resolved.infoHash, magnetUri: trimmed)

                let nonSampleVideos = resolved.videoFiles.filter { !$0.isLikelySample }
                if self.autoPlayLargest || nonSampleVideos.count <= 1 {
                    self.statusMessage = "Đang mở luồng phát..."
                    try await self.beginStreaming(torrentId: resolved.torrentId, fileIndex: resolved.recommendedFileIndex)
                } else {
                    self.isResolving = false
                    self.statusMessage = ""
                    self.showFilePicker = true
                }
            } catch {
                if Task.isCancelled { return }
                self.isResolving = false
                self.statusMessage = ""
                self.errorMessage = HyFormat.errorMessage(error)
            }
        }
    }

    func selectVideoFile(_ file: VideoFileInfo) {
        guard let torrent = resolvedTorrent else { return }
        showFilePicker = false
        isResolving = true
        statusMessage = "Đang chuẩn bị phát \(file.name)..."
        errorMessage = nil

        Task {
            do {
                try await beginStreaming(torrentId: torrent.torrentId, fileIndex: file.fileIndex)
            } catch {
                self.isResolving = false
                self.statusMessage = ""
                self.errorMessage = HyFormat.errorMessage(error)
            }
        }
    }

    func getTorrentFileURL(torrentId: UInt64, fileIndex: UInt32) async throws -> URL {
        guard let client else {
            throw HyStreamError.EngineInit(message: "Engine chưa sẵn sàng")
        }
        let raw = try await client.getFileUrl(torrentId: torrentId, fileIndex: fileIndex)
        guard let url = URL(string: raw) else {
            throw HyStreamError.Internal(message: "URL file không hợp lệ")
        }
        return url
    }

    func cancelResolve() {
        resolveTask?.cancel()
        resolveTask = nil
        isResolving = false
        statusMessage = ""
    }

    func closePlayer() {
        stopStatsPolling()
        let streamToStop = activeStream
        activeStream = nil
        activeImdbId = nil
        activeTorrentSubtitles = []
        streamStats = nil

        guard let client, let stream = streamToStop else { return }
        Task {
            try? await client.stopAndCleanup(torrentId: stream.torrentId)
        }
    }

    func clearCache() {
        guard let client else { return }
        closePlayer()
        Task {
            do {
                try await client.clearAllCache()
                statusMessage = "Đã dọn sạch bộ nhớ tạm torrent."
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if !isResolving {
                    statusMessage = ""
                }
            } catch {
                errorMessage = HyFormat.errorMessage(error)
            }
        }
    }

    func savePreferences() {
        if let data = try? JSONEncoder().encode(providerConfig) {
            UserDefaults.standard.set(data, forKey: providerConfigKey)
        }
        UserDefaults.standard.set(preferredSubtitleLang, forKey: preferredSubLangKey)
        UserDefaults.standard.set(playerEnginePreference.rawValue, forKey: playerEngineKey)
    }

    func handleScenePhaseChange(_ phase: ScenePhase) {
        guard let client else { return }
        switch phase {
        case .active:
            Task {
                if let port = try? await client.ensureServerAlive() {
                    self.localPort = port
                }
                try? await client.resumeAll()
            }
        case .background:
            if activeStream == nil {
                Task {
                    try? await client.pauseAll()
                }
            }
        default:
            break
        }
    }

    func deleteRecent(at offsets: IndexSet) {
        recents.remove(atOffsets: offsets)
        persistRecents()
    }

    // MARK: - Private helpers

    private func beginStreaming(torrentId: UInt64, fileIndex: UInt32) async throws {
        guard let client else { return }
        configureAudioSession()
        let handle = try await client.startStream(torrentId: torrentId, fileIndex: fileIndex)
        self.isResolving = false
        self.statusMessage = ""
        self.activeStream = handle
        self.startStatsPolling(torrentId: torrentId)
    }

    private func startStatsPolling(torrentId: UInt64) {
        stopStatsPolling()
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let client = self.client else { break }
                if let stats = try? await client.getStats(torrentId: torrentId) {
                    self.streamStats = stats
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func stopStatsPolling() {
        statsTask?.cancel()
        statsTask = nil
    }

    private func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true)
        } catch {
            // Non-fatal
        }
    }

    private func prepareCacheDirectory() throws -> URL {
        let fm = FileManager.default
        let caches = try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        var torrentDir = caches.appendingPathComponent("hystream-torrents", isDirectory: true)
        if !fm.fileExists(atPath: torrentDir.path) {
            try fm.createDirectory(at: torrentDir, withIntermediateDirectories: true)
        }
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? torrentDir.setResourceValues(resourceValues)
        return torrentDir
    }

    private func loadPreferences() {
        if let data = UserDefaults.standard.data(forKey: providerConfigKey),
           let decoded = try? JSONDecoder().decode(CustomProviderConfig.self, from: data) {
            providerConfig = decoded
        }
        if let lang = UserDefaults.standard.string(forKey: preferredSubLangKey), !lang.isEmpty {
            preferredSubtitleLang = lang
        }
        if let rawEngine = UserDefaults.standard.string(forKey: playerEngineKey),
           let engine = PlayerEnginePreference(rawValue: rawEngine) {
            playerEnginePreference = engine
        }
    }

    private func loadRecents() {
        guard let data = UserDefaults.standard.data(forKey: recentsKey),
              let decoded = try? JSONDecoder().decode([RecentMagnet].self, from: data)
        else { return }
        recents = decoded
    }

    private func saveRecent(title: String, infoHash: String, magnetUri: String) {
        recents.removeAll { $0.id == infoHash || $0.magnetUri == magnetUri }
        recents.insert(
            RecentMagnet(id: infoHash, title: title, magnetUri: magnetUri, lastWatched: Date()),
            at: 0
        )
        if recents.count > 15 {
            recents = Array(recents.prefix(15))
        }
        persistRecents()
    }

    private func persistRecents() {
        if let data = try? JSONEncoder().encode(recents) {
            UserDefaults.standard.set(data, forKey: recentsKey)
        }
    }
}
