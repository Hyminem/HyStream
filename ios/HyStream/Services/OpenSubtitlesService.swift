import Foundation

struct OpenSubtitleItem: Identifiable, Hashable {
    let id: String
    let langCode: String
    let langDisplay: String
    let fileName: String
    let releaseFormat: String?
    let url: URL
}

struct ParsedMediaQuery {
    let title: String
    let year: Int?
    let season: Int?
    let episode: Int?

    var isSeries: Bool { season != nil && episode != nil }
}

final class OpenSubtitlesService {
    static let shared = OpenSubtitlesService()

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }()

    /// Parses common torrent release filenames into a clean title, optional year, and optional SxxExx.
    func parseFilename(_ rawName: String) -> ParsedMediaQuery {
        // Strip file extension
        var cleaned = (rawName as NSString).deletingPathExtension
        // Replace separators with spaces
        cleaned = cleaned.replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")

        var season: Int?
        var episode: Int?

        // Detect S01E02 pattern
        if let regex = try? NSRegularExpression(pattern: #"(?i)\bS(\d{1,2})E(\d{1,2})\b"#),
           let match = regex.firstMatch(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)),
           let sRange = Range(match.range(at: 1), in: cleaned),
           let eRange = Range(match.range(at: 2), in: cleaned),
           let fullRange = Range(match.range, in: cleaned) {
            season = Int(cleaned[sRange])
            episode = Int(cleaned[eRange])
            cleaned = String(cleaned[..<fullRange.lowerBound])
        }

        // Detect release year (1920..2035)
        var year: Int?
        if let yearRegex = try? NSRegularExpression(pattern: #"\b(19[2-9]\d|20[0-3]\d)\b"#),
           let match = yearRegex.firstMatch(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)),
           let yRange = Range(match.range(at: 1), in: cleaned) {
            year = Int(cleaned[yRange])
            cleaned = String(cleaned[..<yRange.lowerBound])
        }

        // Trim common scene/release tags if no year was matched
        let stopTokens = ["2160p", "1080p", "720p", "480p", "4k", "hdr", "webrip", "web dl", "web", "bluray", "bdrip", "brrip", "dvdrip", "hdrip", "x264", "x265", "h264", "h265", "hevc", "av1", "10bit", "remux", "yts", "yify", "rarbg"]
        for token in stopTokens {
            if let range = cleaned.range(of: " \(token)", options: .caseInsensitive) {
                cleaned = String(cleaned[..<range.lowerBound])
            }
        }

        // Remove leftover brackets/parens
        cleaned = cleaned.replacingOccurrences(of: #"[\[\(\{\]\)\}]"#, with: " ", options: .regularExpression)
        cleaned = cleaned.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        return ParsedMediaQuery(
            title: cleaned.isEmpty ? rawName : cleaned,
            year: year,
            season: season,
            episode: episode
        )
    }

    /// Resolves a movie or series title to an IMDb ID (`tt...`) using Stremio Cinemeta.
    func resolveImdbId(title: String, isSeries: Bool) async -> String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased().hasPrefix("tt"), trimmed.count >= 7 {
            return trimmed.lowercased()
        }

        let mediaType = isSeries ? "series" : "movie"
        guard let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://v3-cinemeta.strem.io/catalog/\(mediaType)/top/search=\(encoded).json")
        else {
            return nil
        }

        do {
            let (data, _) = try await session.data(from: url)
            let decoded = try JSONDecoder().decode(CinemetaCatalogResponse.self, from: data)
            if let first = decoded.metas.first {
                return first.id
            }
            // Fallback to the other catalog type if not found
            let altType = isSeries ? "movie" : "series"
            if let altUrl = URL(string: "https://v3-cinemeta.strem.io/catalog/\(altType)/top/search=\(encoded).json") {
                let (altData, _) = try await session.data(from: altUrl)
                let altDecoded = try JSONDecoder().decode(CinemetaCatalogResponse.self, from: altData)
                return altDecoded.metas.first?.id
            }
        } catch {
            return nil
        }
        return nil
    }

    /// Fetches OpenSubtitles v3 subtitles for an IMDb ID (or optional series season/episode).
    /// Prioritizes Vietnamese (`vie`) and English (`eng`) at the top of the list.
    func fetchSubtitles(
        imdbId: String,
        season: Int? = nil,
        episode: Int? = nil,
        preferredLang: String = "vie"
    ) async throws -> [OpenSubtitleItem] {
        let urlString: String
        if let season, let episode {
            urlString = "https://opensubtitles-v3.strem.io/subtitles/series/\(imdbId):\(season):\(episode).json"
        } else {
            urlString = "https://opensubtitles-v3.strem.io/subtitles/movie/\(imdbId).json"
        }

        guard let url = URL(string: urlString) else {
            return []
        }

        let (data, response) = try await session.data(from: url)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            return []
        }

        let decoded = try JSONDecoder().decode(OpenSubtitlesV3Response.self, from: data)
        let items: [OpenSubtitleItem] = decoded.subtitles.compactMap { raw in
            guard let subURL = URL(string: raw.url) else { return nil }
            let code = (raw.lang ?? "und").lowercased()
            let displayName = Self.languageDisplayName(for: code)
            let name = raw.subtitleFileName?.trimmingCharacters(in: .whitespacesAndNewlines)
            return OpenSubtitleItem(
                id: raw.id,
                langCode: code,
                langDisplay: displayName,
                fileName: (name?.isEmpty == false ? name! : "\(displayName) #\(raw.id).srt"),
                releaseFormat: raw.releaseFormat,
                url: subURL
            )
        }

        return items.sorted { lhs, rhs in
            let lScore = Self.langPriority(lhs.langCode, preferred: preferredLang)
            let rScore = Self.langPriority(rhs.langCode, preferred: preferredLang)
            if lScore != rScore { return lScore < rScore }
            return lhs.fileName < rhs.fileName
        }
    }

    /// Downloads any remote or loopback subtitle URL into a local UTF-8 `.srt` temp file
    /// so MobileVLCKit loads it reliably without HTTP redirect/encoding quirks.
    func downloadSubtitleToTempFile(url: URL, suggestedName: String) async throws -> URL {
        let (data, response) = try await session.data(from: url)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "OpenSubtitles", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: "Không thể tải phụ đề (HTTP \(http.statusCode))"
            ])
        }

        let ext = (suggestedName as NSString).pathExtension.lowercased()
        let safeExt = ["srt", "ass", "ssa", "vtt"].contains(ext) ? ext : "srt"
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("hystream-sub-\(UUID().uuidString).\(safeExt)")

        // Normalize text subtitles to UTF-8 if they aren't already valid UTF-8
        if let utf8Text = String(data: data, encoding: .utf8) {
            try utf8Text.write(to: dest, atomically: true, encoding: .utf8)
        } else if let latinText = String(data: data, encoding: .windowsCP1252) {
            try latinText.write(to: dest, atomically: true, encoding: .utf8)
        } else {
            try data.write(to: dest, options: .atomic)
        }

        return dest
    }

    private static func langPriority(_ code: String, preferred: String) -> Int {
        if code == preferred.lowercased() { return 0 }
        if code == "vie" || code == "vi" { return 1 }
        if code == "eng" || code == "en" { return 2 }
        return 3
    }

    static func languageDisplayName(for code: String) -> String {
        switch code.lowercased() {
        case "vie", "vi": return "Tiếng Việt"
        case "eng", "en": return "English"
        case "chi", "zho", "zh": return "中文"
        case "jpn", "ja": return "日本語"
        case "kor", "ko": return "한국어"
        case "fra", "fre", "fr": return "Français"
        case "spa", "es": return "Español"
        case "ger", "deu", "de": return "Deutsch"
        case "tha", "th": return "ไทย"
        case "ind", "id": return "Indonesia"
        default: return code.uppercased()
        }
    }
}

private struct OpenSubtitlesV3Response: Decodable {
    let subtitles: [RawSubtitle]

    struct RawSubtitle: Decodable {
        let id: String
        let url: String
        let lang: String?
        let subtitleFileName: String?
        let releaseFormat: String?
    }
}

struct CinemetaCatalogResponse: Decodable {
    let metas: [CinemetaItem]
}

struct CinemetaMetaDetailResponse: Decodable {
    let meta: CinemetaItem
}

struct CinemetaItem: Identifiable, Decodable, Hashable {
    let id: String
    let type: String?
    let name: String
    let poster: String?
    let background: String?
    let description: String?
    let releaseInfo: String?
    let imdbRating: String?
    let genres: [String]?
}
