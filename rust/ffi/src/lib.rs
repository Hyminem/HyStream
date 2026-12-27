use std::sync::{Arc, Once};

use hystream_core::{
    EngineConfig as CoreEngineConfig, HyStreamEngine as CoreEngine, HyStreamError as CoreError,
    ResolvedTorrent as CoreResolvedTorrent, StreamHandle as CoreStreamHandle,
    StreamState as CoreStreamState, StreamStats as CoreStreamStats,
    SubtitleFileInfo as CoreSubtitleFileInfo, VideoFileInfo as CoreVideoFileInfo,
};
use tracing_subscriber::EnvFilter;

uniffi::setup_scaffolding!();

static LOG_INIT: Once = Once::new();

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum HyStreamError {
    #[error("Link magnet không hợp lệ: {message}")]
    InvalidMagnet { message: String },

    #[error("Hết thời gian tải metadata ({timeout_secs}s). Không tìm thấy peer.")]
    MetadataTimeout { timeout_secs: u32 },

    #[error("Torrent không chứa file video nào có thể phát")]
    NoVideoFiles,

    #[error("Không tìm thấy torrent (ID: {torrent_id})")]
    TorrentNotFound { torrent_id: u64 },

    #[error("Chỉ số file không hợp lệ: {file_index}")]
    InvalidFileIndex { file_index: u32 },

    #[error("Không thể khởi tạo engine: {message}")]
    EngineInit { message: String },

    #[error("Lỗi hệ thống: {message}")]
    Internal { message: String },
}

impl From<CoreError> for HyStreamError {
    fn from(err: CoreError) -> Self {
        match err {
            CoreError::InvalidMagnet(message) => Self::InvalidMagnet { message },
            CoreError::MetadataTimeout(timeout_secs) => Self::MetadataTimeout { timeout_secs },
            CoreError::NoVideoFiles => Self::NoVideoFiles,
            CoreError::TorrentNotFound(torrent_id) => Self::TorrentNotFound { torrent_id },
            CoreError::InvalidFileIndex(file_index) => Self::InvalidFileIndex { file_index },
            CoreError::EngineInit(message) => Self::EngineInit { message },
            CoreError::Internal(message) => Self::Internal { message },
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct EngineConfig {
    pub cache_dir: String,
    pub max_peers_per_torrent: u32,
    pub enable_dht: bool,
    pub disable_lsd: bool,
}

impl From<EngineConfig> for CoreEngineConfig {
    fn from(c: EngineConfig) -> Self {
        Self {
            cache_dir: c.cache_dir,
            max_peers_per_torrent: c.max_peers_per_torrent,
            enable_dht: c.enable_dht,
            disable_lsd: c.disable_lsd,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct VideoFileInfo {
    pub file_index: u32,
    pub name: String,
    pub path: String,
    pub size_bytes: u64,
    pub mime_type: String,
    pub is_likely_sample: bool,
}

impl From<CoreVideoFileInfo> for VideoFileInfo {
    fn from(v: CoreVideoFileInfo) -> Self {
        Self {
            file_index: v.file_index,
            name: v.name,
            path: v.path,
            size_bytes: v.size_bytes,
            mime_type: v.mime_type,
            is_likely_sample: v.is_likely_sample,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct SubtitleFileInfo {
    pub file_index: u32,
    pub name: String,
    pub path: String,
    pub size_bytes: u64,
}

impl From<CoreSubtitleFileInfo> for SubtitleFileInfo {
    fn from(s: CoreSubtitleFileInfo) -> Self {
        Self {
            file_index: s.file_index,
            name: s.name,
            path: s.path,
            size_bytes: s.size_bytes,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct ResolvedTorrent {
    pub torrent_id: u64,
    pub info_hash: String,
    pub name: String,
    pub total_size_bytes: u64,
    pub video_files: Vec<VideoFileInfo>,
    pub subtitle_files: Vec<SubtitleFileInfo>,
    pub recommended_file_index: u32,
}

impl From<CoreResolvedTorrent> for ResolvedTorrent {
    fn from(r: CoreResolvedTorrent) -> Self {
        Self {
            torrent_id: r.torrent_id,
            info_hash: r.info_hash,
            name: r.name,
            total_size_bytes: r.total_size_bytes,
            video_files: r.video_files.into_iter().map(Into::into).collect(),
            subtitle_files: r.subtitle_files.into_iter().map(Into::into).collect(),
            recommended_file_index: r.recommended_file_index,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct StreamHandle {
    pub torrent_id: u64,
    pub file_index: u32,
    pub file_name: String,
    pub size_bytes: u64,
    pub mime_type: String,
    pub stream_url: String,
}

impl From<CoreStreamHandle> for StreamHandle {
    fn from(h: CoreStreamHandle) -> Self {
        Self {
            torrent_id: h.torrent_id,
            file_index: h.file_index,
            file_name: h.file_name,
            size_bytes: h.size_bytes,
            mime_type: h.mime_type,
            stream_url: h.stream_url,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum StreamState {
    Initializing,
    Live,
    Paused,
    Error,
}

impl From<CoreStreamState> for StreamState {
    fn from(s: CoreStreamState) -> Self {
        match s {
            CoreStreamState::Initializing => Self::Initializing,
            CoreStreamState::Live => Self::Live,
            CoreStreamState::Paused => Self::Paused,
            CoreStreamState::Error => Self::Error,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct StreamStats {
    pub state: StreamState,
    pub download_speed_bps: u64,
    pub upload_speed_bps: u64,
    pub active_peers: u32,
    pub seeders: u32,
    pub seen_peers: u32,
    pub downloaded_bytes: u64,
    pub file_size_bytes: u64,
    pub progress_percent: f64,
    pub error_message: Option<String>,
}

impl From<CoreStreamStats> for StreamStats {
    fn from(s: CoreStreamStats) -> Self {
        Self {
            state: s.state.into(),
            download_speed_bps: s.download_speed_bps,
            upload_speed_bps: s.upload_speed_bps,
            active_peers: s.active_peers,
            seeders: s.seeders,
            seen_peers: s.seen_peers,
            downloaded_bytes: s.downloaded_bytes,
            file_size_bytes: s.file_size_bytes,
            progress_percent: s.progress_percent,
            error_message: s.error_message,
        }
    }
}

#[derive(uniffi::Object)]
pub struct HyStreamClient {
    inner: Arc<CoreEngine>,
}

/// Initializes structured logging once per process. Safe to call multiple times from Swift.
#[uniffi::export]
pub fn init_logging(level: String) {
    LOG_INIT.call_once(|| {
        let filter = EnvFilter::try_new(&level).unwrap_or_else(|_| EnvFilter::new("info"));
        let _ = tracing_subscriber::fmt()
            .with_env_filter(filter)
            .with_ansi(false)
            .try_init();
    });
}

/// Fast synchronous validation for magnet links or 40-char hex infohashes.
#[uniffi::export]
pub fn is_valid_magnet(input: String) -> bool {
    hystream_core::validate_magnet_input(&input).is_ok()
}

/// Creates and starts the BitTorrent + loopback HTTP streaming engine.
#[uniffi::export(async_runtime = "tokio")]
pub async fn create_hystream_client(
    config: EngineConfig,
) -> Result<Arc<HyStreamClient>, HyStreamError> {
    let engine = CoreEngine::new(config.into()).await?;
    Ok(Arc::new(HyStreamClient {
        inner: Arc::new(engine),
    }))
}

#[uniffi::export(async_runtime = "tokio")]
impl HyStreamClient {
    pub async fn local_port(&self) -> u16 {
        self.inner.local_port().await
    }

    pub async fn ensure_server_alive(&self) -> Result<u16, HyStreamError> {
        Ok(self.inner.ensure_server_alive().await?)
    }

    pub async fn resolve_magnet(
        &self,
        magnet_uri: String,
        timeout_secs: u32,
    ) -> Result<ResolvedTorrent, HyStreamError> {
        let resolved = self.inner.resolve_magnet(&magnet_uri, timeout_secs).await?;
        Ok(resolved.into())
    }

    pub async fn start_stream(
        &self,
        torrent_id: u64,
        file_index: u32,
    ) -> Result<StreamHandle, HyStreamError> {
        let handle = self.inner.start_stream(torrent_id, file_index).await?;
        Ok(handle.into())
    }

    pub async fn get_file_url(
        &self,
        torrent_id: u64,
        file_index: u32,
    ) -> Result<String, HyStreamError> {
        Ok(self.inner.get_file_url(torrent_id, file_index).await?)
    }

    pub async fn get_stats(&self, torrent_id: u64) -> Result<StreamStats, HyStreamError> {
        let stats = self.inner.get_stats(torrent_id).await?;
        Ok(stats.into())
    }

    pub async fn stop_and_cleanup(&self, torrent_id: u64) -> Result<(), HyStreamError> {
        self.inner.stop_and_cleanup(torrent_id).await?;
        Ok(())
    }

    pub async fn pause_all(&self) -> Result<(), HyStreamError> {
        self.inner.pause_all().await?;
        Ok(())
    }

    pub async fn resume_all(&self) -> Result<(), HyStreamError> {
        self.inner.resume_all().await?;
        Ok(())
    }

    pub async fn clear_all_cache(&self) -> Result<(), HyStreamError> {
        self.inner.clear_all_cache().await?;
        Ok(())
    }
}
