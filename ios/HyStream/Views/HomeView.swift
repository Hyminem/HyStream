import SwiftUI

struct HomeView: View {
    @ObservedObject var viewModel: HyStreamViewModel

    var body: some View {
        TabView {
            MagnetHomeTab(viewModel: viewModel)
                .tabItem {
                    Label("Magnet", systemImage: "bolt.fill")
                }

            DiscoverView(viewModel: viewModel)
                .tabItem {
                    Label("Khám phá", systemImage: "film.stack")
                }

            SettingsTab(viewModel: viewModel)
                .tabItem {
                    Label("Cài đặt", systemImage: "gearshape.fill")
                }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $viewModel.showFilePicker) {
            if let torrent = viewModel.resolvedTorrent {
                FilePickerSheet(torrent: torrent) { selected in
                    viewModel.selectVideoFile(selected)
                }
            }
        }
        .fullScreenCover(item: Binding(
            get: { viewModel.activeStream.map(ActiveStreamWrapper.init) },
            set: { if $0 == nil { viewModel.closePlayer() } }
        )) { wrapper in
            VLCPlayerScreen(
                stream: wrapper.handle,
                imdbId: viewModel.activeImdbId,
                torrentSubtitles: viewModel.activeTorrentSubtitles,
                preferredSubLang: viewModel.preferredSubtitleLang,
                stats: viewModel.streamStats,
                fetchTorrentFileURL: { tid, fidx in
                    try await viewModel.getTorrentFileURL(torrentId: tid, fileIndex: fidx)
                },
                onClose: { viewModel.closePlayer() }
            )
        }
    }
}

private struct MagnetHomeTab: View {
    @ObservedObject var viewModel: HyStreamViewModel

    var body: some View {
        NavigationStack {
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.06, green: 0.06, blue: 0.11), Color(red: 0.03, green: 0.03, blue: 0.06)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 20) {
                        headerCard
                        magnetInputCard

                        if viewModel.isResolving {
                            resolvingCard
                        }

                        if let error = viewModel.errorMessage {
                            errorBanner(error)
                        } else if !viewModel.statusMessage.isEmpty && !viewModel.isResolving {
                            infoBanner(viewModel.statusMessage)
                        }

                        if !viewModel.recents.isEmpty {
                            recentsSection
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 12)
                    .padding(.bottom, 32)
                }
            }
            .navigationBarHidden(true)
        }
    }

    private var headerCard: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 4) {
                Text("HyStream")
                    .font(.system(size: 32, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                Text("Dán magnet là xem ngay — kèm OpenSubtitles")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.65))
            }
            Spacer()
            HStack(spacing: 6) {
                Circle()
                    .fill(viewModel.isEngineReady ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(viewModel.isEngineReady ? "Rust Core" : "Đang khởi động")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.white.opacity(0.08), in: Capsule())
        }
    }

    private var magnetInputCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Link Magnet hoặc InfoHash")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.7))

            HStack(spacing: 8) {
                TextField("magnet:?xt=urn:btih:...", text: $viewModel.magnetInput, axis: .vertical)
                    .lineLimit(2...4)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.footnote.monospaced())
                    .foregroundStyle(.white)

                if !viewModel.magnetInput.isEmpty {
                    Button {
                        viewModel.magnetInput = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.white.opacity(0.45))
                    }
                }
            }
            .padding(12)
            .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))

            HStack(spacing: 12) {
                Button {
                    viewModel.pasteAndWatch()
                } label: {
                    Label("Dán & Xem ngay", systemImage: "doc.on.clipboard.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!viewModel.isEngineReady || viewModel.isResolving)

                Button {
                    viewModel.openMagnet(viewModel.magnetInput)
                } label: {
                    Label("Phát", systemImage: "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 13)
                }
                .buttonStyle(.bordered)
                .tint(.white)
                .disabled(!viewModel.isEngineReady || viewModel.isResolving || viewModel.magnetInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            Toggle(isOn: $viewModel.autoPlayLargest) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Phát ngay file video chính")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.9))
                    Text("Tắt để hiện danh sách chọn tập với torrent phim bộ")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            .tint(.accentColor)
        }
        .padding(16)
        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .stroke(.white.opacity(0.09), lineWidth: 1)
        )
    }

    private var resolvingCard: some View {
        HStack(spacing: 14) {
            ProgressView()
                .tint(.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(viewModel.statusMessage.isEmpty ? "Đang kết nối torrent..." : viewModel.statusMessage)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                Text("Đang tìm peers qua DHT & Trackers")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.6))
            }
            Spacer()
            Button("Hủy") {
                viewModel.cancelResolve()
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.red)
        }
        .padding(14)
        .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 14))
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.9))
            Spacer()
            Button {
                viewModel.errorMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
        .padding(14)
        .background(Color.red.opacity(0.16), in: RoundedRectangle(cornerRadius: 14))
    }

    private func infoBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.9))
            Spacer()
        }
        .padding(14)
        .background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 14))
    }

    private var recentsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Gần đây")
                .font(.headline)
                .foregroundStyle(.white.opacity(0.9))

            VStack(spacing: 8) {
                ForEach(viewModel.recents) { item in
                    Button {
                        viewModel.magnetInput = item.magnetUri
                        viewModel.openMagnet(item.magnetUri)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "play.rectangle.fill")
                                .font(.title3)
                                .foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Text(item.lastWatched.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption2)
                                    .foregroundStyle(.white.opacity(0.5))
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.35))
                        }
                        .padding(12)
                        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

private struct SettingsTab: View {
    @ObservedObject var viewModel: HyStreamViewModel
    @State private var savedBanner: Bool = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Phụ đề (OpenSubtitles)") {
                    Picker("Ngôn ngữ ưu tiên", selection: $viewModel.preferredSubtitleLang) {
                        Text("Tiếng Việt (vie)").tag("vie")
                        Text("English (eng)").tag("eng")
                    }
                    .onChange(of: viewModel.preferredSubtitleLang) { _ in
                        viewModel.savePreferences()
                    }
                }

                Section {
                    Toggle("Internet Archive (Phim Public Domain)", isOn: $viewModel.providerConfig.enableInternetArchive)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("API chuẩn YTS v2 (tùy chọn)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("https://example.com/api/v2", text: $viewModel.providerConfig.ytsApiBaseUrl)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .font(.footnote.monospaced())
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Torznab / Prowlarr / Jackett URL (tùy chọn)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("http://192.168.1.x:9696/1/api", text: $viewModel.providerConfig.torznabUrl)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .font(.footnote.monospaced())
                    }

                    SecureField("Torznab API Key (nếu có)", text: $viewModel.providerConfig.torznabApiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.footnote.monospaced())

                    Button {
                        viewModel.savePreferences()
                        savedBanner = true
                        Task {
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            savedBanner = false
                        }
                    } label: {
                        HStack {
                            Label("Lưu cấu hình nguồn tìm kiếm", systemImage: "checkmark.circle")
                            if savedBanner {
                                Spacer()
                                Text("Đã lưu ✓")
                                    .font(.caption.bold())
                                    .foregroundStyle(.green)
                            }
                        }
                    }
                } header: {
                    Text("Nguồn tìm kiếm phim (Tự cấu hình)")
                } footer: {
                    Text("Bạn có thể tự nhập địa chỉ API chuẩn YTS v2 (endpoint /list_movies.json) hoặc máy chủ Prowlarr/Jackett Torznab cá nhân để tìm và phát trực tiếp trong tab Khám phá.")
                }

                Section("Engine Rust (librqbit)") {
                    LabeledContent("Cổng HTTP cục bộ", value: viewModel.localPort > 0 ? "127.0.0.1:\(viewModel.localPort)" : "Đang khởi tạo")
                    LabeledContent("URL Scheme", value: "magnet://")
                    Button(role: .destructive) {
                        viewModel.clearCache()
                    } label: {
                        Label("Xóa toàn bộ cache torrent tạm", systemImage: "trash")
                    }
                }

                Section("Thông tin") {
                    LabeledContent("Ứng dụng", value: "HyStream 0.2.0")
                    LabeledContent("Trình phát", value: "MobileVLCKit 3.7.2 + Cinema UI")
                    LabeledContent("Phụ đề", value: "OpenSubtitles v3 + Torrent + Files")
                }
            }
            .navigationTitle("Cài đặt")
        }
    }
}

private struct ActiveStreamWrapper: Identifiable {
    let handle: StreamHandle
    var id: String { "\(handle.torrentId)-\(handle.fileIndex)-\(handle.streamUrl)" }
}
