use std::path::Path;

use serde::{Deserialize, Serialize};

const VIDEO_EXTENSIONS: &[&str] = &[
    "mkv", "mp4", "m4v", "mov", "webm", "avi", "ts", "m2ts", "flv", "wmv", "mpg", "mpeg", "ogv",
    "3gp",
];

const SUBTITLE_EXTENSIONS: &[&str] = &["srt", "ass", "ssa", "vtt", "sub"];

/// Files smaller than 150 MiB whose path contains "sample" are marked as sample clips.
const SAMPLE_MAX_BYTES: u64 = 150 * 1024 * 1024;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct VideoFileInfo {
    pub file_index: u32,
    pub name: String,
    pub path: String,
    pub size_bytes: u64,
    pub mime_type: String,
    pub is_likely_sample: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SubtitleFileInfo {
    pub file_index: u32,
    pub name: String,
    pub path: String,
    pub size_bytes: u64,
}

pub fn is_video_path(path: &str) -> bool {
    extension_lower(path)
        .map(|ext| VIDEO_EXTENSIONS.contains(&ext.as_str()))
        .unwrap_or(false)
}

pub fn is_subtitle_path(path: &str) -> bool {
    extension_lower(path)
        .map(|ext| SUBTITLE_EXTENSIONS.contains(&ext.as_str()))
        .unwrap_or(false)
}

pub fn is_likely_sample(path: &str, size_bytes: u64) -> bool {
    if size_bytes > SAMPLE_MAX_BYTES {
        return false;
    }
    let lower = path.to_ascii_lowercase();
    lower.contains("sample") || lower.contains("trailer")
}

pub fn mime_type_for_path(path: &str) -> String {
    match extension_lower(path).as_deref() {
        Some("mkv") => "video/x-matroska".to_string(),
        Some("mp4") | Some("m4v") => "video/mp4".to_string(),
        Some("mov") => "video/quicktime".to_string(),
        Some("webm") => "video/webm".to_string(),
        Some("avi") => "video/x-msvideo".to_string(),
        Some("ts") | Some("m2ts") => "video/mp2t".to_string(),
        Some("flv") => "video/x-flv".to_string(),
        Some("wmv") => "video/x-ms-wmv".to_string(),
        Some("mpg") | Some("mpeg") => "video/mpeg".to_string(),
        Some("ogv") => "video/ogg".to_string(),
        Some("3gp") => "video/3gpp".to_string(),
        _ => mime_guess::from_path(path)
            .first_raw()
            .unwrap_or("application/octet-stream")
            .to_string(),
    }
}

pub fn file_name_from_path(path: &str) -> String {
    Path::new(path)
        .file_name()
        .and_then(|n| n.to_str())
        .map(|s| s.to_string())
        .unwrap_or_else(|| path.to_string())
}

/// Extract playable video files and choose the best default video file index.
/// Prefers the largest non-sample video file; falls back to the largest video file overall.
pub fn select_videos(entries: &[(u32, String, u64)]) -> (Vec<VideoFileInfo>, Option<u32>) {
    let mut videos: Vec<VideoFileInfo> = entries
        .iter()
        .filter(|(_, path, size)| *size > 0 && is_video_path(path))
        .map(|(idx, path, size)| VideoFileInfo {
            file_index: *idx,
            name: file_name_from_path(path),
            path: path.clone(),
            size_bytes: *size,
            mime_type: mime_type_for_path(path),
            is_likely_sample: is_likely_sample(path, *size),
        })
        .collect();

    // Sort naturally by path so multi-episode season packs display in episode order.
    videos.sort_by(|a, b| a.path.to_lowercase().cmp(&b.path.to_lowercase()));

    let recommended = videos
        .iter()
        .filter(|v| !v.is_likely_sample)
        .max_by_key(|v| v.size_bytes)
        .or_else(|| videos.iter().max_by_key(|v| v.size_bytes))
        .map(|v| v.file_index);

    (videos, recommended)
}

pub fn select_subtitles(entries: &[(u32, String, u64)]) -> Vec<SubtitleFileInfo> {
    let mut subs: Vec<SubtitleFileInfo> = entries
        .iter()
        .filter(|(_, path, size)| *size > 0 && is_subtitle_path(path))
        .map(|(idx, path, size)| SubtitleFileInfo {
            file_index: *idx,
            name: file_name_from_path(path),
            path: path.clone(),
            size_bytes: *size,
        })
        .collect();
    subs.sort_by(|a, b| a.path.to_lowercase().cmp(&b.path.to_lowercase()));
    subs
}

fn extension_lower(path: &str) -> Option<String> {
    Path::new(path)
        .extension()
        .and_then(|e| e.to_str())
        .map(|s| s.to_ascii_lowercase())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn skips_sample_and_picks_main_movie() {
        let entries = vec![
            (0, "Movie/Sample/sample.mkv".to_string(), 45 * 1024 * 1024),
            (1, "Movie/README.txt".to_string(), 2048),
            (2, "Movie/Main.2025.1080p.mkv".to_string(), 2_500_000_000),
            (3, "Movie/Main.2025.vi.srt".to_string(), 65_000),
        ];

        let (videos, recommended) = select_videos(&entries);
        assert_eq!(videos.len(), 2);
        assert_eq!(recommended, Some(2));
        assert!(videos.iter().find(|v| v.file_index == 0).unwrap().is_likely_sample);
        assert!(!videos.iter().find(|v| v.file_index == 2).unwrap().is_likely_sample);

        let subs = select_subtitles(&entries);
        assert_eq!(subs.len(), 1);
        assert_eq!(subs[0].file_index, 3);
    }

    #[test]
    fn returns_none_when_no_video_exists() {
        let entries = vec![
            (0, "Album/01.flac".to_string(), 30_000_000),
            (1, "Album/cover.jpg".to_string(), 500_000),
        ];
        let (videos, recommended) = select_videos(&entries);
        assert!(videos.is_empty());
        assert_eq!(recommended, None);
    }

    #[test]
    fn maps_mkv_mime_type_correctly() {
        assert_eq!(mime_type_for_path("Show.S01E01.MKV"), "video/x-matroska");
        assert_eq!(mime_type_for_path("clip.mp4"), "video/mp4");
    }
}
