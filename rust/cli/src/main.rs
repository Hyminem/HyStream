use std::time::Duration;

use anyhow::{Context, Result};
use hystream_core::{EngineConfig, HyStreamEngine};
use tracing_subscriber::EnvFilter;

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info")),
        )
        .init();

    let mut args = std::env::args().skip(1);
    let Some(magnet) = args.next() else {
        eprintln!("Cách dùng: hystream-cli \"magnet:?xt=urn:btih:...\" [file_index]");
        std::process::exit(1);
    };
    let explicit_file_idx = args.next().and_then(|s| s.parse::<u32>().ok());

    let engine = HyStreamEngine::new(EngineConfig::default())
        .await
        .context("Khởi tạo HyStreamEngine thất bại")?;

    println!("Đang phân giải metadata từ magnet...");
    let resolved = engine.resolve_magnet(&magnet, 60).await?;

    println!("Tên torrent : {}", resolved.name);
    println!("InfoHash    : {}", resolved.info_hash);
    println!("Danh sách file video:");
    for v in &resolved.video_files {
        let marker = if v.file_index == resolved.recommended_file_index {
            "*"
        } else {
            " "
        };
        let sample_tag = if v.is_likely_sample { " [sample]" } else { "" };
        println!(
            "  [{marker}] #{}: {} ({:.1} MiB){}",
            v.file_index,
            v.path,
            v.size_bytes as f64 / (1024.0 * 1024.0),
            sample_tag
        );
    }

    let target_idx = explicit_file_idx.unwrap_or(resolved.recommended_file_index);
    let stream = engine.start_stream(resolved.torrent_id, target_idx).await?;

    println!("\nStream sẵn sàng! Mở bằng VLC / mpv:");
    println!("  {}\n", stream.stream_url);
    println!("Nhấn Ctrl+C để dừng và dọn cache tạm.");

    let mut ticker = tokio::time::interval(Duration::from_secs(2));
    loop {
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {
                println!("\nĐang dừng và dọn dẹp cache...");
                engine.stop_and_cleanup(resolved.torrent_id).await?;
                break;
            }
            _ = ticker.tick() => {
                if let Ok(stats) = engine.get_stats(resolved.torrent_id).await {
                    println!(
                        "[{:?}] {:.1}% | ↓ {:.2} MB/s | peers: {} (seeders: {}, seen: {})",
                        stats.state,
                        stats.progress_percent,
                        stats.download_speed_bps as f64 / (1024.0 * 1024.0),
                        stats.active_peers,
                        stats.seeders,
                        stats.seen_peers,
                    );
                }
            }
        }
    }

    Ok(())
}
