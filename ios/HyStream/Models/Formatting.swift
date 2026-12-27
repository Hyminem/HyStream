import Foundation

extension VideoFileInfo: Identifiable {
    public var id: UInt32 { fileIndex }
}

extension SubtitleFileInfo: Identifiable {
    public var id: UInt32 { fileIndex }
}

struct RecentMagnet: Identifiable, Codable, Equatable {
    let id: String
    let title: String
    let magnetUri: String
    let lastWatched: Date
}

enum HyFormat {
    static func bytes(_ value: UInt64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(min(value, UInt64(Int64.max))))
    }

    static func speed(_ bytesPerSec: UInt64) -> String {
        if bytesPerSec == 0 {
            return "0 KB/s"
        }
        let kb = Double(bytesPerSec) / 1024.0
        if kb < 1024.0 {
            return String(format: "%.0f KB/s", kb)
        }
        let mb = kb / 1024.0
        return String(format: "%.2f MB/s", mb)
    }

    static func duration(milliseconds: Int32) -> String {
        guard milliseconds > 0 else { return "00:00" }
        let totalSeconds = Int(milliseconds) / 1000
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    static func errorMessage(_ error: Error) -> String {
        if let hyErr = error as? HyStreamError {
            switch hyErr {
            case .InvalidMagnet(let message):
                return "Link magnet không hợp lệ: \(message)"
            case .MetadataTimeout(let timeoutSecs):
                return "Hết thời gian chờ metadata (\(timeoutSecs)s). Kiểm tra mạng hoặc thử torrent có nhiều seeder hơn."
            case .NoVideoFiles:
                return "Torrent này không chứa file video nào có thể phát."
            case .TorrentNotFound(let torrentId):
                return "Không tìm thấy phiên torrent #\(torrentId)."
            case .InvalidFileIndex(let fileIndex):
                return "Không tìm thấy file số #\(fileIndex) trong torrent."
            case .EngineInit(let message):
                return "Không thể khởi chạy Rust engine: \(message)"
            case .Internal(let message):
                return "Lỗi hệ thống: \(message)"
            }
        }
        return error.localizedDescription
    }
}
