import SwiftUI

struct DiscoverView: View {
    @ObservedObject var viewModel: HyStreamViewModel

    @State private var query: String = ""
    @State private var catalogItems: [CinemetaItem] = []
    @State private var directStreams: [SearchStreamResult] = []
    @State private var isLoadingCatalog: Bool = false
    @State private var isSearchingStreams: Bool = false
    @State private var selectedMovie: CinemetaItem?

    private let columns = [
        GridItem(.adaptive(minimum: 112), spacing: 14)
    ]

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
                    VStack(alignment: .leading, spacing: 18) {
                        searchBar

                        if !directStreams.isEmpty {
                            directStreamsSection
                        }

                        if isLoadingCatalog {
                            HStack {
                                Spacer()
                                ProgressView("Đang tải danh sách phim...")
                                    .tint(.accentColor)
                                Spacer()
                            }
                            .padding(.vertical, 36)
                        } else {
                            Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Phim nổi bật (Cinemeta)" : "Kết quả tìm kiếm")
                                .font(.headline)
                                .foregroundStyle(.white.opacity(0.9))

                            LazyVGrid(columns: columns, spacing: 16) {
                                ForEach(catalogItems) { item in
                                    Button {
                                        selectedMovie = item
                                    } label: {
                                        MoviePosterCard(item: item)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 32)
                }
            }
            .navigationTitle("Khám phá")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $selectedMovie) { movie in
                MovieDetailSheet(movie: movie, viewModel: viewModel)
            }
            .task {
                if catalogItems.isEmpty {
                    await loadTrending()
                }
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.white.opacity(0.5))
                TextField("Tìm tên phim (VD: Inception, Night of the Living Dead)...", text: $query)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .foregroundStyle(.white)
                    .onSubmit {
                        Task { await performSearch() }
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                        directStreams = []
                        Task { await loadTrending() }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.white.opacity(0.45))
                    }
                }
            }
            .padding(11)
            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))

            Button("Tìm") {
                Task { await performSearch() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private var directStreamsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Nguồn phát trực tiếp")
                    .font(.headline)
                    .foregroundStyle(.white)
                Spacer()
                if isSearchingStreams {
                    ProgressView()
                }
            }

            ForEach(directStreams.prefix(8)) { result in
                StreamResultRow(result: result) {
                    viewModel.openMagnet(result.magnetUri, imdbId: result.imdbId)
                }
            }
        }
    }

    private func loadTrending() async {
        isLoadingCatalog = true
        defer { isLoadingCatalog = false }
        if let items = try? await CatalogSearchService.shared.fetchTrendingMovies() {
            catalogItems = items
        }
    }

    private func performSearch() async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        isLoadingCatalog = true
        isSearchingStreams = true

        async let catalogTask = try? CatalogSearchService.shared.searchCatalog(query: trimmed)
        async let streamsTask = CatalogSearchService.shared.searchStreams(query: trimmed, config: viewModel.providerConfig)

        catalogItems = await catalogTask ?? []
        isLoadingCatalog = false

        directStreams = await streamsTask
        isSearchingStreams = false
    }
}

private struct MoviePosterCard: View {
    let item: CinemetaItem

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(.white.opacity(0.07))

                if let posterStr = item.poster, let url = URL(string: posterStr) {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let image):
                            image
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        default:
                            Image(systemName: "film")
                                .font(.title2)
                                .foregroundStyle(.white.opacity(0.3))
                        }
                    }
                } else {
                    Image(systemName: "film")
                        .font(.title2)
                        .foregroundStyle(.white.opacity(0.3))
                }
            }
            .aspectRatio(2 / 3, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 12))

            Text(item.name)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(2)

            if let year = item.releaseInfo, !year.isEmpty {
                Text(year)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.55))
            }
        }
    }
}

private struct MovieDetailSheet: View {
    let movie: CinemetaItem
    @ObservedObject var viewModel: HyStreamViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var detail: CinemetaItem?
    @State private var streams: [SearchStreamResult] = []
    @State private var subtitleCount: Int?
    @State private var isLoadingStreams: Bool = true

    private var activeItem: CinemetaItem { detail ?? movie }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(alignment: .top, spacing: 14) {
                        MoviePosterCard(item: activeItem)
                            .frame(width: 112)

                        VStack(alignment: .leading, spacing: 8) {
                            Text(activeItem.name)
                                .font(.title3.bold())

                            HStack(spacing: 10) {
                                if let year = activeItem.releaseInfo, !year.isEmpty {
                                    Text(year)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                if let rating = activeItem.imdbRating, !rating.isEmpty {
                                    Label(rating, systemImage: "star.fill")
                                        .font(.caption.bold())
                                        .foregroundStyle(.yellow)
                                }
                                Text(activeItem.id)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }

                            if let count = subtitleCount {
                                Label("OpenSubtitles: \(count) phụ đề sẵn sàng", systemImage: "captions.bubble.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            }

                            if let desc = activeItem.description, !desc.isEmpty {
                                Text(desc)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(5)
                            }
                        }
                    }

                    // Quick paste magnet bound to this movie's IMDb ID (auto-loads OpenSubtitles!)
                    Button {
                        dismiss()
                        viewModel.pasteAndWatch(imdbId: activeItem.id)
                    } label: {
                        Label("Dán Magnet & Xem kèm OpenSubtitles phim này", systemImage: "doc.on.clipboard.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)

                    Divider()

                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Nguồn tìm kiếm đã cấu hình")
                                .font(.headline)
                            Spacer()
                            if isLoadingStreams {
                                ProgressView()
                            }
                        }

                        if !isLoadingStreams && streams.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Chưa tìm thấy luồng tự động từ nguồn hiện tại.")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Text("Bạn có thể dán trực tiếp link magnet bằng nút ở trên, hoặc vào tab Cài đặt -> Nguồn tìm kiếm để gắn API YTS-compatible / Torznab (Prowlarr/Jackett) của riêng bạn.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(12)
                            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
                        } else {
                            ForEach(streams) { result in
                                StreamResultRow(result: result) {
                                    dismiss()
                                    viewModel.openMagnet(result.magnetUri, imdbId: activeItem.id)
                                }
                            }
                        }
                    }
                }
                .padding(16)
            }
            .navigationTitle("Chi tiết phim")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Đóng") { dismiss() }
                }
            }
            .task {
                async let detailTask = CatalogSearchService.shared.fetchMovieDetail(
                    id: movie.id,
                    type: movie.type ?? "movie"
                )
                async let subsTask = try? OpenSubtitlesService.shared.fetchSubtitles(
                    imdbId: movie.id,
                    preferredLang: viewModel.preferredSubtitleLang
                )
                async let streamsTask = CatalogSearchService.shared.searchStreams(
                    query: movie.name,
                    imdbId: movie.id,
                    config: viewModel.providerConfig
                )

                detail = await detailTask
                if let subs = await subsTask {
                    subtitleCount = subs.count
                }
                streams = await streamsTask
                isLoadingStreams = false
            }
        }
    }
}

struct StreamResultRow: View {
    let result: SearchStreamResult
    let onPlay: () -> Void

    var body: some View {
        Button(action: onPlay) {
            HStack(spacing: 12) {
                Image(systemName: "play.circle.fill")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)

                VStack(alignment: .leading, spacing: 4) {
                    Text(result.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .lineLimit(2)

                    HStack(spacing: 8) {
                        Text(result.sourceName)
                            .font(.caption2.bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.2), in: Capsule())
                            .foregroundStyle(Color.accentColor)

                        if !result.quality.isEmpty {
                            Text(result.quality)
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.75))
                        }
                        if !result.sizeText.isEmpty {
                            Text(result.sizeText)
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.65))
                        }
                        if result.seeders > 0 {
                            Text("↑ \(result.seeders)")
                                .font(.caption2.bold())
                                .foregroundStyle(.green)
                        }
                    }
                }
                Spacer()
            }
            .padding(12)
            .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }
}
