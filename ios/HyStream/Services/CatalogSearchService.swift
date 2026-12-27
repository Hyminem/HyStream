import Foundation

struct SearchStreamResult: Identifiable, Hashable {
    let id: String
    let title: String
    let quality: String
    let sizeText: String
    let seeders: Int
    let peers: Int
    let magnetUri: String
    let sourceName: String
    let imdbId: String?
}

struct CustomProviderConfig: Codable, Equatable {
    /// Optional YTS-v2 compatible JSON API base URL configured by the user (e.g. https://your-mirror/api/v2).
    var ytsApiBaseUrl: String = ""
    /// Optional Torznab (Prowlarr / Jackett) API URL (e.g. http://192.168.1.10:9696/1/api).
    var torznabUrl: String = ""
    var torznabApiKey: String = ""
    /// Built-in public domain Internet Archive movie torrent search.
    var enableInternetArchive: Bool = true
}

final class CatalogSearchService {
    static let shared = CatalogSearchService()

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        return URLSession(configuration: config)
    }()

    private static let publicTrackers: [String] = [
        "udp://tracker.opentrackr.org:1337/announce",
        "udp://open.stealth.si:80/announce",
        "udp://tracker.torrent.eu.org:451/announce",
        "udp://tracker.bittor.pw:1337/announce",
        "udp://public.popcorn-tracker.org:6969/announce",
        "udp://tracker.dler.org:6969/announce",
        "udp://exodus.desync.com:6969/announce",
        "udp://open.demonii.com:1337/announce"
    ]

    // MARK: - Cinemeta Public Movie & Series Catalog (Metadata + Posters + IMDb IDs)

    func fetchTrendingMovies() async throws -> [CinemetaItem] {
        guard let url = URL(string: "https://v3-cinemeta.strem.io/catalog/movie/top.json") else {
            return []
        }
        let (data, _) = try await session.data(from: url)
        let decoded = try JSONDecoder().decode(CinemetaCatalogResponse.self, from: data)
        return Array(decoded.metas.prefix(40))
    }

    func searchCatalog(query: String) async throws -> [CinemetaItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let movieURL = URL(string: "https://v3-cinemeta.strem.io/catalog/movie/top/search=\(encoded).json")
        else {
            return []
        }

        async let moviesTask: [CinemetaItem] = fetchCatalogList(url: movieURL)
        let seriesURL = URL(string: "https://v3-cinemeta.strem.io/catalog/series/top/search=\(encoded).json")
        async let seriesTask: [CinemetaItem] = seriesURL != nil ? fetchCatalogList(url: seriesURL!) : []

        let (movies, series) = await (moviesTask, seriesTask)
        var merged: [CinemetaItem] = []
        var seen = Set<String>()
        for item in movies + series {
            if seen.insert(item.id).inserted {
                merged.append(item)
            }
        }
        return Array(merged.prefix(30))
    }

    func fetchMovieDetail(id: String, type: String = "movie") async -> CinemetaItem? {
        guard let url = URL(string: "https://v3-cinemeta.strem.io/meta/\(type)/\(id).json") else {
            return nil
        }
        do {
            let (data, _) = try await session.data(from: url)
            return try JSONDecoder().decode(CinemetaMetaDetailResponse.self, from: data).meta
        } catch {
            return nil
        }
    }

    private func fetchCatalogList(url: URL) async -> [CinemetaItem] {
        do {
            let (data, _) = try await session.data(from: url)
            return try JSONDecoder().decode(CinemetaCatalogResponse.self, from: data).metas
        } catch {
            return []
        }
    }

    // MARK: - Multi-Provider Torrent Search (User-configured Indexers + Internet Archive)

    func searchStreams(
        query: String,
        imdbId: String? = nil,
        config: CustomProviderConfig
    ) async -> [SearchStreamResult] {
        var results: [SearchStreamResult] = []

        await withTaskGroup(of: [SearchStreamResult].self) { group in
            let ytsBase = config.ytsApiBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            if !ytsBase.isEmpty {
                group.addTask {
                    await self.searchYtsCompatibleAPI(baseUrl: ytsBase, query: imdbId ?? query)
                }
            }

            let torznab = config.torznabUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            if !torznab.isEmpty {
                group.addTask {
                    await self.searchTorznab(baseUrl: torznab, apiKey: config.torznabApiKey, query: query, imdbId: imdbId)
                }
            }

            if config.enableInternetArchive {
                group.addTask {
                    await self.searchInternetArchive(query: query, imdbId: imdbId)
                }
            }

            for await batch in group {
                results.append(contentsOf: batch)
            }
        }

        return results.sorted { $0.seeders > $1.seeders }
    }

    func testCustomProvider(config: CustomProviderConfig) async -> String {
        let ytsBase = config.ytsApiBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let torznab = config.torznabUrl.trimmingCharacters(in: .whitespacesAndNewlines)

        if ytsBase.isEmpty && torznab.isEmpty {
            return "Chưa nhập URL API nào. Hiện chỉ đang bật Internet Archive."
        }

        var parts: [String] = []
        if !ytsBase.isEmpty {
            let res = await searchYtsCompatibleAPI(baseUrl: ytsBase, query: "a")
            if res.isEmpty {
                parts.append("API YTS v2: Không trả về kết quả (kiểm tra lại domain/mạng)")
            } else {
                parts.append("API YTS v2: Kết nối OK (\(res.count) luồng)")
            }
        }
        if !torznab.isEmpty {
            let res = await searchTorznab(baseUrl: torznab, apiKey: config.torznabApiKey, query: "test", imdbId: nil)
            parts.append("Torznab: Nhận \(res.count) kết quả")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - User-configured YTS-v2 compatible JSON API

    private func searchYtsCompatibleAPI(baseUrl: String, query: String) async -> [SearchStreamResult] {
        var normalized = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalized.lowercased().hasPrefix("http://") && !normalized.lowercased().hasPrefix("https://") {
            normalized = "https://\(normalized)"
        }
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }

        let endpoint: String
        if normalized.hasSuffix("/list_movies.json") {
            endpoint = normalized
        } else if normalized.hasSuffix("/api/v2") {
            endpoint = "\(normalized)/list_movies.json"
        } else {
            endpoint = "\(normalized)/api/v2/list_movies.json"
        }

        guard var comps = URLComponents(string: endpoint) else { return [] }
        comps.queryItems = [
            URLQueryItem(name: "query_term", value: query),
            URLQueryItem(name: "limit", value: "20"),
            URLQueryItem(name: "sort_by", value: "seeds")
        ]
        guard let url = comps.url else { return [] }

        do {
            let (data, _) = try await session.data(from: url)
            let decoded = try JSONDecoder().decode(YtsListResponse.self, from: data)
            let movies = decoded.data?.movies ?? []
            var out: [SearchStreamResult] = []
            for movie in movies {
                for torrent in movie.torrents ?? [] {
                    let magnet = Self.buildMagnet(hash: torrent.hash, displayName: "\(movie.title) (\(movie.year ?? 0)) [\(torrent.quality ?? "HD")]")
                    out.append(SearchStreamResult(
                        id: "yts-\(movie.id)-\(torrent.hash)",
                        title: "\(movie.title)\(movie.year.map { " (\($0))" } ?? "")",
                        quality: [torrent.quality, torrent.type?.uppercased()].compactMap { $0 }.joined(separator: " · "),
                        sizeText: torrent.size ?? "",
                        seeders: torrent.seeds ?? 0,
                        peers: torrent.peers ?? 0,
                        magnetUri: magnet,
                        sourceName: "Custom API",
                        imdbId: movie.imdb_code
                    ))
                }
            }
            return out
        } catch {
            return []
        }
    }

    // MARK: - User-configured Torznab (Prowlarr / Jackett) XML API

    private func searchTorznab(baseUrl: String, apiKey: String, query: String, imdbId: String?) async -> [SearchStreamResult] {
        guard var comps = URLComponents(string: baseUrl) else { return [] }
        var items = comps.queryItems ?? []
        items.append(URLQueryItem(name: "t", value: "search"))
        items.append(URLQueryItem(name: "q", value: query))
        if !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "apikey", value: apiKey.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        comps.queryItems = items
        guard let url = comps.url else { return [] }

        do {
            let (data, _) = try await session.data(from: url)
            let parser = TorznabXMLParser(imdbId: imdbId)
            return parser.parse(data: data)
        } catch {
            return []
        }
    }

    // MARK: - Built-in Internet Archive (Public Domain Movies)

    private func searchInternetArchive(query: String, imdbId: String?) async -> [SearchStreamResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var comps = URLComponents(string: "https://archive.org/advancedsearch.php")
        else { return [] }

        comps.queryItems = [
            URLQueryItem(name: "q", value: "title:(\(trimmed)) AND mediatype:movies AND format:(BitTorrent)"),
            URLQueryItem(name: "fl[]", value: "identifier"),
            URLQueryItem(name: "fl[]", value: "title"),
            URLQueryItem(name: "fl[]", value: "year"),
            URLQueryItem(name: "fl[]", value: "downloads"),
            URLQueryItem(name: "rows", value: "8"),
            URLQueryItem(name: "output", value: "json")
        ]
        guard let url = comps.url else { return [] }

        do {
            let (data, _) = try await session.data(from: url)
            let decoded = try JSONDecoder().decode(ArchiveSearchResponse.self, from: data)
            let docs = decoded.response?.docs ?? []

            var out: [SearchStreamResult] = []
            for doc in docs.prefix(5) {
                if let magnet = await fetchArchiveInfoHashMagnet(identifier: doc.identifier, title: doc.title ?? doc.identifier) {
                    out.append(SearchStreamResult(
                        id: "ia-\(doc.identifier)",
                        title: doc.title ?? doc.identifier,
                        quality: doc.year.map { "Public Domain · \($0)" } ?? "Public Domain",
                        sizeText: "Archive.org",
                        seeders: max(1, (doc.downloads ?? 10) / 100),
                        peers: 0,
                        magnetUri: magnet,
                        sourceName: "Internet Archive",
                        imdbId: imdbId
                    ))
                }
            }
            return out
        } catch {
            return []
        }
    }

    private func fetchArchiveInfoHashMagnet(identifier: String, title: String) async -> String? {
        guard let url = URL(string: "https://archive.org/metadata/\(identifier)/files") else { return nil }
        do {
            let (data, _) = try await session.data(from: url)
            let decoded = try JSONDecoder().decode(ArchiveFilesResponse.self, from: data)
            if let btih = decoded.result?.compactMap({ $0.btih }).first, btih.count == 40 {
                return Self.buildMagnet(hash: btih, displayName: title)
            }
        } catch {
            return nil
        }
        return nil
    }

    static func buildMagnet(hash: String, displayName: String) -> String {
        let encodedName = displayName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? displayName
        let trackers = publicTrackers
            .compactMap { $0.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) }
            .map { "&tr=\($0)" }
            .joined()
        return "magnet:?xt=urn:btih:\(hash)&dn=\(encodedName)\(trackers)"
    }
}

// MARK: - API Response Models

private struct YtsListResponse: Decodable {
    let data: YtsData?
    struct YtsData: Decodable {
        let movies: [YtsMovie]?
    }
    struct YtsMovie: Decodable {
        let id: Int
        let imdb_code: String?
        let title: String
        let year: Int?
        let torrents: [YtsTorrent]?
    }
    struct YtsTorrent: Decodable {
        let hash: String
        let quality: String?
        let type: String?
        let seeds: Int?
        let peers: Int?
        let size: String?
    }
}

private struct ArchiveSearchResponse: Decodable {
    let response: Body?
    struct Body: Decodable {
        let docs: [Doc]?
    }
    struct Doc: Decodable {
        let identifier: String
        let title: String?
        let year: String?
        let downloads: Int?
    }
}

private struct ArchiveFilesResponse: Decodable {
    let result: [FileEntry]?
    struct FileEntry: Decodable {
        let btih: String?
    }
}

// MARK: - Minimal Torznab XML Parser

private final class TorznabXMLParser: NSObject, XMLParserDelegate {
    private let imdbId: String?
    private var results: [SearchStreamResult] = []
    private var inItem = false
    private var currentElement = ""
    private var title = ""
    private var link = ""
    private var magnet = ""
    private var sizeBytes: UInt64 = 0
    private var seeders = 0
    private var peers = 0

    init(imdbId: String?) {
        self.imdbId = imdbId
    }

    func parse(data: Data) -> [SearchStreamResult] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return results
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentElement = elementName
        if elementName == "item" {
            inItem = true
            title = ""
            link = ""
            magnet = ""
            sizeBytes = 0
            seeders = 0
            peers = 0
        } else if inItem {
            if elementName == "enclosure", let url = attributeDict["url"], url.lowercased().hasPrefix("magnet:") {
                magnet = url
            } else if elementName.hasSuffix("attr"), let name = attributeDict["name"], let value = attributeDict["value"] {
                switch name.lowercased() {
                case "magneturl":
                    magnet = value
                case "seeders":
                    seeders = Int(value) ?? 0
                case "peers":
                    peers = Int(value) ?? 0
                case "size":
                    sizeBytes = UInt64(value) ?? 0
                default:
                    break
                }
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard inItem else { return }
        switch currentElement {
        case "title": title += string
        case "link": link += string
        case "size":
            if let v = UInt64(string.trimmingCharacters(in: .whitespacesAndNewlines)) {
                sizeBytes = v
            }
        default: break
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName == "item" {
            inItem = false
            let finalMagnet = magnet.isEmpty && link.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("magnet:")
                ? link.trimmingCharacters(in: .whitespacesAndNewlines)
                : magnet
            let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !finalMagnet.isEmpty && !cleanTitle.isEmpty {
                results.append(SearchStreamResult(
                    id: "tz-\(results.count)-\(finalMagnet.hashValue)",
                    title: cleanTitle,
                    quality: "Torznab",
                    sizeText: sizeBytes > 0 ? HyFormat.bytes(sizeBytes) : "",
                    seeders: seeders,
                    peers: peers,
                    magnetUri: finalMagnet,
                    sourceName: "Torznab",
                    imdbId: imdbId
                ))
            }
        }
        currentElement = ""
    }
}
