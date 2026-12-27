use std::{
    collections::{HashMap, HashSet},
    path::PathBuf,
    sync::Arc,
    time::Duration,
};

use librqbit::{
    AddTorrent, AddTorrentOptions, AddTorrentResponse, DhtSessionConfig, Session, SessionOptions,
    TorrentStatsState, api::TorrentIdOrHash,
};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use tokio::sync::Mutex;
use tracing::{info, warn};

use crate::{
    error::{HyStreamError, Result},
    selector::{SubtitleFileInfo, VideoFileInfo, select_subtitles, select_videos},
    server::{LocalServerHandle, start_local_server},
};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EngineConfig {
    /// Directory where temporary torrent pieces are stored (e.g., iOS Library/Caches/torrents).
    pub cache_dir: String,
    /// Maximum concurrent peer connections per torrent (conservative default for iOS Jetsam).
    pub max_peers_per_torrent: u32,
    /// Enable Mainline DHT peer discovery.
    pub enable_dht: bool,
    /// Disable Local Service Discovery multicast (recommended on iOS to avoid Local Network prompts).
    pub disable_lsd: bool,
}

impl Default for EngineConfig {
    fn default() -> Self {
        Self {
            cache_dir: std::env::temp_dir()
                .join("hystream-cache")
                .to_string_lossy()
                .to_string(),
            max_peers_per_torrent: 50,
            enable_dht: true,
            disable_lsd: true,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ResolvedTorrent {
    pub torrent_id: u64,
    pub info_hash: String,
    pub name: String,
    pub total_size_bytes: u64,
    pub video_files: Vec<VideoFileInfo>,
    pub subtitle_files: Vec<SubtitleFileInfo>,
    pub recommended_file_index: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StreamHandle {
    pub torrent_id: u64,
    pub file_index: u32,
    pub file_name: String,
    pub size_bytes: u64,
    pub mime_type: String,
    pub stream_url: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum StreamState {
    Initializing,
    Live,
    Paused,
    Error,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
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

pub struct HyStreamEngine {
    session: Arc<Session>,
    server: Mutex<LocalServerHandle>,
    cache_dir: PathBuf,
    active_file_map: Mutex<HashMap<usize, usize>>,
}

impl HyStreamEngine {
    pub async fn new(config: EngineConfig) -> Result<Self> {
        let cache_dir = PathBuf::from(&config.cache_dir);
        tokio::fs::create_dir_all(&cache_dir)
            .await
            .map_err(|e| HyStreamError::EngineInit(format!("create cache dir failed: {e}")))?;

        let dht = if config.enable_dht {
            Some(DhtSessionConfig {
                bootstrap_addrs: None,
                port: None,
                persistence: None, // Keep iOS Caches directory clean
            })
        } else {
            None
        };

        let opts = SessionOptions {
            dht,
            disable_trackers: false,
            fastresume: false,
            persistence: None,
            peer_limit: Some(config.max_peers_per_torrent.max(5) as usize),
            disable_local_service_discovery: config.disable_lsd,
            client_name_and_version: Some("HyStream/0.1.0".to_string()),
            ..Default::default()
        };

        let session = Session::new_with_opts(cache_dir.clone(), opts)
            .await
            .map_err(|e| HyStreamError::EngineInit(format!("librqbit session failed: {e:#}")))?;

        let token = generate_session_token();
        let server = start_local_server(session.clone(), token)
            .await
            .map_err(|e| HyStreamError::EngineInit(format!("local HTTP server failed: {e}")))?;

        info!(port = server.addr.port(), cache_dir = %cache_dir.display(), "HyStreamEngine initialized");

        Ok(Self {
            session,
            server: Mutex::new(server),
            cache_dir,
            active_file_map: Mutex::new(HashMap::new()),
        })
    }

    pub async fn local_port(&self) -> u16 {
        self.server.lock().await.addr.port()
    }

    /// Rebinds the loopback HTTP server if iOS reclaimed the listening socket after background suspension.
    pub async fn ensure_server_alive(&self) -> Result<u16> {
        let server = self.server.lock().await;
        if tokio::net::TcpStream::connect(server.addr).await.is_ok() {
            return Ok(server.addr.port());
        }
        let token = server.token.clone();
        drop(server);

        warn!("loopback HTTP server unreachable after suspend; rebinding");
        let new_server = start_local_server(self.session.clone(), token)
            .await
            .map_err(|e| HyStreamError::Internal(format!("rebind HTTP server failed: {e}")))?;
        let port = new_server.addr.port();
        let mut guard = self.server.lock().await;
        guard.shutdown();
        *guard = new_server;
        Ok(port)
    }

    /// Accepts a `magnet:?xt=...` URI or 40-char hex infohash, resolves torrent metadata via DHT/trackers,
    /// and returns playable video files with a recommended default file.
    pub async fn resolve_magnet(
        &self,
        magnet_uri: &str,
        timeout_secs: u32,
    ) -> Result<ResolvedTorrent> {
        let trimmed = magnet_uri.trim();
        validate_magnet_input(trimmed)?;

        let add_opts = AddTorrentOptions {
            overwrite: true,
            paused: false,
            ..Default::default()
        };

        let timeout = Duration::from_secs(timeout_secs.max(5) as u64);
        let response = tokio::time::timeout(
            timeout,
            self.session
                .add_torrent(AddTorrent::from_url(trimmed), Some(add_opts)),
        )
        .await
        .map_err(|_| HyStreamError::MetadataTimeout(timeout_secs))?
        .map_err(|e| HyStreamError::Internal(format!("add_torrent failed: {e:#}")))?;

        let (id, handle) = match response {
            AddTorrentResponse::Added(id, h) | AddTorrentResponse::AlreadyManaged(id, h) => (id, h),
            AddTorrentResponse::ListOnly(_) => {
                return Err(HyStreamError::Internal(
                    "unexpected list_only response".to_string(),
                ));
            }
        };

        let (name, total_size_bytes, entries) = handle
            .with_metadata(|meta| {
                let title = meta
                    .info
                    .name()
                    .map(|n| n.into_owned())
                    .or_else(|| handle.name())
                    .unwrap_or_else(|| handle.info_hash().as_string());

                let mut total = 0u64;
                let mut files = Vec::with_capacity(meta.file_infos.len());
                for (idx, fi) in meta.file_infos.iter().enumerate() {
                    total = total.saturating_add(fi.len);
                    files.push((
                        idx as u32,
                        fi.relative_filename.to_string_lossy().to_string(),
                        fi.len,
                    ));
                }
                (title, total, files)
            })
            .map_err(|e| HyStreamError::Internal(format!("metadata read failed: {e:#}")))?;

        let (video_files, recommended_opt) = select_videos(&entries);
        let subtitle_files = select_subtitles(&entries);

        let Some(recommended_file_index) = recommended_opt else {
            let _ = self.session.delete(TorrentIdOrHash::Id(id), true).await;
            return Err(HyStreamError::NoVideoFiles);
        };

        Ok(ResolvedTorrent {
            torrent_id: id as u64,
            info_hash: handle.info_hash().as_string(),
            name,
            total_size_bytes,
            video_files,
            subtitle_files,
            recommended_file_index,
        })
    }

    /// Focuses downloading on `file_index`, ensures playback is live, and returns the loopback HTTP URL.
    pub async fn start_stream(&self, torrent_id: u64, file_index: u32) -> Result<StreamHandle> {
        let tid = torrent_id as usize;
        let fidx = file_index as usize;

        let handle = self
            .session
            .get(TorrentIdOrHash::Id(tid))
            .ok_or(HyStreamError::TorrentNotFound(torrent_id))?;

        let (file_name, size_bytes, mime_type, subtitle_indices) = handle
            .with_metadata(|meta| {
                let target = meta.file_infos.get(fidx).map(|fi| {
                    let path = fi.relative_filename.to_string_lossy().to_string();
                    let name = crate::selector::file_name_from_path(&path);
                    let mime = crate::selector::mime_type_for_path(&path);
                    (name, fi.len, mime)
                });
                let sub_idxs: Vec<usize> = meta
                    .file_infos
                    .iter()
                    .enumerate()
                    .filter(|(_, fi)| {
                        fi.len > 0
                            && fi.len <= 10 * 1024 * 1024
                            && crate::selector::is_subtitle_path(
                                &fi.relative_filename.to_string_lossy(),
                            )
                    })
                    .map(|(i, _)| i)
                    .collect();
                target.map(|(name, len, mime)| (name, len, mime, sub_idxs))
            })
            .map_err(|e| HyStreamError::Internal(format!("metadata unavailable: {e:#}")))?
            .ok_or(HyStreamError::InvalidFileIndex(file_index))?;

        // Focus bandwidth on the chosen video file + any bundled subtitle files.
        let mut only_files = HashSet::with_capacity(1 + subtitle_indices.len());
        only_files.insert(fidx);
        for sidx in subtitle_indices {
            only_files.insert(sidx);
        }
        if let Err(err) = self.session.update_only_files(&handle, &only_files).await {
            warn!(torrent_id, file_index, "update_only_files warning: {err:#}");
        }

        // Ensure torrent is actively downloading.
        if matches!(handle.stats().state, TorrentStatsState::Paused) {
            self.session
                .unpause(&handle)
                .await
                .map_err(|e| HyStreamError::Internal(format!("unpause failed: {e:#}")))?;
        }

        self.ensure_server_alive().await?;
        let stream_url = self.server.lock().await.stream_url(tid, fidx, &file_name);
        self.active_file_map.lock().await.insert(tid, fidx);

        info!(torrent_id, file_index, file_name = %file_name, "stream ready");

        Ok(StreamHandle {
            torrent_id,
            file_index,
            file_name,
            size_bytes,
            mime_type,
            stream_url,
        })
    }

    /// Returns a loopback HTTP URL for any file in an active torrent (e.g., bundled .srt/.ass subtitle).
    pub async fn get_file_url(&self, torrent_id: u64, file_index: u32) -> Result<String> {
        let tid = torrent_id as usize;
        let fidx = file_index as usize;

        let handle = self
            .session
            .get(TorrentIdOrHash::Id(tid))
            .ok_or(HyStreamError::TorrentNotFound(torrent_id))?;

        let file_name = handle
            .with_metadata(|meta| {
                meta.file_infos.get(fidx).map(|fi| {
                    let path = fi.relative_filename.to_string_lossy().to_string();
                    crate::selector::file_name_from_path(&path)
                })
            })
            .map_err(|e| HyStreamError::Internal(format!("metadata unavailable: {e:#}")))?
            .ok_or(HyStreamError::InvalidFileIndex(file_index))?;

        self.ensure_server_alive().await?;
        Ok(self.server.lock().await.stream_url(tid, fidx, &file_name))
    }

    pub async fn get_stats(&self, torrent_id: u64) -> Result<StreamStats> {
        let tid = torrent_id as usize;
        let handle = self
            .session
            .get(TorrentIdOrHash::Id(tid))
            .ok_or(HyStreamError::TorrentNotFound(torrent_id))?;

        let stats = handle.stats();
        let active_fidx = self.active_file_map.lock().await.get(&tid).copied();

        let (downloaded_bytes, file_size_bytes) = if let Some(fidx) = active_fidx {
            let file_len = handle
                .with_metadata(|m| m.file_infos.get(fidx).map(|f| f.len))
                .ok()
                .flatten()
                .unwrap_or(stats.total_bytes);
            let file_dl = stats
                .file_progress
                .get(fidx)
                .copied()
                .unwrap_or(stats.progress_bytes);
            (file_dl, file_len)
        } else {
            (stats.progress_bytes, stats.total_bytes)
        };

        let progress_percent = if file_size_bytes > 0 {
            (downloaded_bytes as f64 / file_size_bytes as f64 * 100.0).clamp(0.0, 100.0)
        } else {
            0.0
        };

        let (download_speed_bps, upload_speed_bps, active_peers, seeders, seen_peers) =
            if let Some(live) = &stats.live {
                (
                    live.download_speed.as_bytes(),
                    live.upload_speed.as_bytes(),
                    live.snapshot.peer_stats.live,
                    live.snapshot.peer_stats.live_seeders,
                    live.snapshot.peer_stats.seen,
                )
            } else {
                (0, 0, 0, 0, 0)
            };

        let state = match stats.state {
            TorrentStatsState::Initializing { .. } => StreamState::Initializing,
            TorrentStatsState::Live => StreamState::Live,
            TorrentStatsState::Paused => StreamState::Paused,
            TorrentStatsState::Error => StreamState::Error,
        };

        Ok(StreamStats {
            state,
            download_speed_bps,
            upload_speed_bps,
            active_peers,
            seeders,
            seen_peers,
            downloaded_bytes,
            file_size_bytes,
            progress_percent,
            error_message: stats.error,
        })
    }

    pub async fn stop_and_cleanup(&self, torrent_id: u64) -> Result<()> {
        let tid = torrent_id as usize;
        self.active_file_map.lock().await.remove(&tid);
        if self.session.get(TorrentIdOrHash::Id(tid)).is_some() {
            self.session
                .delete(TorrentIdOrHash::Id(tid), true)
                .await
                .map_err(|e| HyStreamError::Internal(format!("delete torrent failed: {e:#}")))?;
        }
        Ok(())
    }

    pub async fn pause_all(&self) -> Result<()> {
        let handles = self.session.with_torrents(|iter| {
            iter.map(|(_, h)| h.clone()).collect::<Vec<_>>()
        });
        for handle in handles {
            if let Err(err) = self.session.pause(&handle).await {
                warn!(torrent_id = handle.id(), "pause warning: {err:#}");
            }
        }
        Ok(())
    }

    pub async fn resume_all(&self) -> Result<()> {
        self.ensure_server_alive().await?;
        let handles = self.session.with_torrents(|iter| {
            iter.map(|(_, h)| h.clone()).collect::<Vec<_>>()
        });
        for handle in handles {
            if matches!(handle.stats().state, TorrentStatsState::Paused) {
                if let Err(err) = self.session.unpause(&handle).await {
                    warn!(torrent_id = handle.id(), "resume warning: {err:#}");
                }
            }
        }
        Ok(())
    }

    /// Stops all torrents and removes any leftover temporary files in `cache_dir`.
    pub async fn clear_all_cache(&self) -> Result<()> {
        let ids = self.session.with_torrents(|iter| {
            iter.map(|(id, _)| id).collect::<Vec<_>>()
        });
        for id in ids {
            let _ = self.session.delete(TorrentIdOrHash::Id(id), true).await;
        }
        self.active_file_map.lock().await.clear();

        if let Ok(mut entries) = tokio::fs::read_dir(&self.cache_dir).await {
            while let Ok(Some(entry)) = entries.next_entry().await {
                let path = entry.path();
                if path.is_dir() {
                    let _ = tokio::fs::remove_dir_all(&path).await;
                } else {
                    let _ = tokio::fs::remove_file(&path).await;
                }
            }
        }
        Ok(())
    }
}

pub fn validate_magnet_input(input: &str) -> Result<()> {
    let trimmed = input.trim();
    if trimmed.is_empty() {
        return Err(HyStreamError::InvalidMagnet("Link trống".to_string()));
    }
    let lower = trimmed.to_ascii_lowercase();
    if lower.starts_with("magnet:?") && lower.contains("xt=urn:") {
        return Ok(());
    }
    if trimmed.len() == 40 && trimmed.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Ok(());
    }
    Err(HyStreamError::InvalidMagnet(
        "Cần link bắt đầu bằng magnet:?xt=urn:btih:... hoặc mã infohash 40 ký tự hex".to_string(),
    ))
}

fn generate_session_token() -> String {
    let mut buf = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut buf);
    buf.iter().map(|b| format!("{b:02x}")).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_magnet_and_infohash() {
        assert!(validate_magnet_input(
            "magnet:?xt=urn:btih:cab507494d02ebb1178b38f2e9d7be299c86b862&dn=BigBuckBunny"
        )
        .is_ok());
        assert!(validate_magnet_input("cab507494d02ebb1178b38f2e9d7be299c86b862").is_ok());
        assert!(validate_magnet_input("https://example.com/movie.mp4").is_err());
        assert!(validate_magnet_input("").is_err());
    }
}
