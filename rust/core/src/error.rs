use thiserror::Error;

#[derive(Debug, Error)]
pub enum HyStreamError {
    #[error("Link magnet không hợp lệ: {0}")]
    InvalidMagnet(String),

    #[error("Hết thời gian tải metadata ({0}s). Không tìm thấy peer nào cho torrent này.")]
    MetadataTimeout(u32),

    #[error("Torrent không chứa file video nào có thể phát")]
    NoVideoFiles,

    #[error("Không tìm thấy torrent với ID {0}")]
    TorrentNotFound(u64),

    #[error("Chỉ số file {0} không hợp lệ")]
    InvalidFileIndex(u32),

    #[error("Không thể khởi tạo engine: {0}")]
    EngineInit(String),

    #[error("Lỗi nội bộ: {0}")]
    Internal(String),
}

pub type Result<T> = std::result::Result<T, HyStreamError>;
