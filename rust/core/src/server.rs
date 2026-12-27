use std::{io::SeekFrom, net::SocketAddr, sync::Arc};

use axum::{
    Router,
    body::Body,
    extract::{Path, Query, State},
    http::{HeaderMap, HeaderValue, Method, StatusCode, header},
    response::{IntoResponse, Response},
    routing::get,
};
use http_range_header::parse_range_header;
use librqbit::{Session, api::TorrentIdOrHash};
use serde::Deserialize;
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncSeekExt},
    net::TcpListener,
    sync::oneshot,
};
use tokio_util::io::ReaderStream;
use tracing::{debug, warn};

use crate::selector::mime_type_for_path;

/// Chunk size for streaming reads over loopback HTTP.
const STREAM_READ_CAPACITY: usize = 64 * 1024;

#[derive(Clone)]
struct ServerState {
    session: Arc<Session>,
    token: Arc<str>,
}

#[derive(Deserialize)]
struct StreamQuery {
    token: Option<String>,
}

#[derive(Deserialize)]
struct StreamPath {
    torrent_id: usize,
    file_index: usize,
}

#[derive(Deserialize)]
struct StreamPathWithName {
    torrent_id: usize,
    file_index: usize,
    #[serde(rename = "filename")]
    _filename: String,
}

pub struct LocalServerHandle {
    pub addr: SocketAddr,
    pub token: String,
    shutdown_tx: Option<oneshot::Sender<()>>,
}

impl LocalServerHandle {
    pub fn stream_url(&self, torrent_id: usize, file_index: usize, file_name: &str) -> String {
        let encoded_name = percent_encode_filename(file_name);
        format!(
            "http://127.0.0.1:{}/stream/{}/{}/{}?token={}",
            self.addr.port(),
            torrent_id,
            file_index,
            encoded_name,
            self.token
        )
    }

    pub fn health_url(&self) -> String {
        format!("http://127.0.0.1:{}/health", self.addr.port())
    }

    pub fn shutdown(&mut self) {
        if let Some(tx) = self.shutdown_tx.take() {
            let _ = tx.send(());
        }
    }
}

impl Drop for LocalServerHandle {
    fn drop(&mut self) {
        self.shutdown();
    }
}

pub async fn start_local_server(
    session: Arc<Session>,
    token: String,
) -> std::io::Result<LocalServerHandle> {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;

    let state = ServerState {
        session,
        token: Arc::from(token.as_str()),
    };

    let app = Router::new()
        .route("/health", get(handle_health))
        .route(
            "/stream/{torrent_id}/{file_index}",
            get(handle_stream_bare).head(handle_head_bare),
        )
        .route(
            "/stream/{torrent_id}/{file_index}/{filename}",
            get(handle_stream_named).head(handle_head_named),
        )
        .with_state(state);

    let (shutdown_tx, shutdown_rx) = oneshot::channel::<()>();

    tokio::spawn(async move {
        let server = axum::serve(listener, app).with_graceful_shutdown(async move {
            let _ = shutdown_rx.await;
        });
        if let Err(err) = server.await {
            warn!("local HTTP server exited with error: {err}");
        }
    });

    Ok(LocalServerHandle {
        addr,
        token,
        shutdown_tx: Some(shutdown_tx),
    })
}

async fn handle_health() -> impl IntoResponse {
    (StatusCode::OK, "ok")
}

async fn handle_head_bare(
    State(state): State<ServerState>,
    Path(path): Path<StreamPath>,
    Query(query): Query<StreamQuery>,
    headers: HeaderMap,
) -> Response {
    serve_file(
        state,
        path.torrent_id,
        path.file_index,
        query.token.as_deref(),
        &headers,
        Method::HEAD,
    )
    .await
}

async fn handle_head_named(
    State(state): State<ServerState>,
    Path(path): Path<StreamPathWithName>,
    Query(query): Query<StreamQuery>,
    headers: HeaderMap,
) -> Response {
    serve_file(
        state,
        path.torrent_id,
        path.file_index,
        query.token.as_deref(),
        &headers,
        Method::HEAD,
    )
    .await
}

async fn handle_stream_bare(
    State(state): State<ServerState>,
    Path(path): Path<StreamPath>,
    Query(query): Query<StreamQuery>,
    headers: HeaderMap,
) -> Response {
    serve_file(
        state,
        path.torrent_id,
        path.file_index,
        query.token.as_deref(),
        &headers,
        Method::GET,
    )
    .await
}

async fn handle_stream_named(
    State(state): State<ServerState>,
    Path(path): Path<StreamPathWithName>,
    Query(query): Query<StreamQuery>,
    headers: HeaderMap,
) -> Response {
    serve_file(
        state,
        path.torrent_id,
        path.file_index,
        query.token.as_deref(),
        &headers,
        Method::GET,
    )
    .await
}

async fn serve_file(
    state: ServerState,
    torrent_id: usize,
    file_index: usize,
    provided_token: Option<&str>,
    req_headers: &HeaderMap,
    method: Method,
) -> Response {
    if provided_token != Some(state.token.as_ref()) {
        return (StatusCode::UNAUTHORIZED, "unauthorized").into_response();
    }

    let Some(handle) = state.session.get(TorrentIdOrHash::Id(torrent_id)) else {
        return (StatusCode::NOT_FOUND, "torrent not found").into_response();
    };

    let file_meta = handle.with_metadata(|meta| {
        meta.file_infos.get(file_index).map(|fi| {
            let path_str = fi.relative_filename.to_string_lossy().to_string();
            (fi.len, mime_type_for_path(&path_str))
        })
    });

    let (total_len, mime_type) = match file_meta {
        Ok(Some(meta)) => meta,
        Ok(None) => return (StatusCode::NOT_FOUND, "file index not found").into_response(),
        Err(_) => return (StatusCode::SERVICE_UNAVAILABLE, "metadata not ready").into_response(),
    };

    let mut out_headers = HeaderMap::new();
    out_headers.insert(header::ACCEPT_RANGES, HeaderValue::from_static("bytes"));
    out_headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    if let Ok(mime_val) = HeaderValue::from_str(&mime_type) {
        out_headers.insert(header::CONTENT_TYPE, mime_val);
    }

    let range_spec = match parse_single_range(req_headers, total_len) {
        Ok(r) => r,
        Err(()) => {
            if let Ok(val) = HeaderValue::from_str(&format!("bytes */{total_len}")) {
                out_headers.insert(header::CONTENT_RANGE, val);
            }
            return (StatusCode::RANGE_NOT_SATISFIABLE, out_headers, Body::empty()).into_response();
        }
    };

    // HEAD responds immediately from metadata without blocking on piece downloads.
    if method == Method::HEAD {
        if let Some((start, end_inclusive)) = range_spec {
            let content_len = end_inclusive - start + 1;
            insert_content_length(&mut out_headers, content_len);
            insert_content_range(&mut out_headers, start, end_inclusive, total_len);
            return (StatusCode::PARTIAL_CONTENT, out_headers, Body::empty()).into_response();
        }
        insert_content_length(&mut out_headers, total_len);
        return (StatusCode::OK, out_headers, Body::empty()).into_response();
    }

    let mut file_stream = match handle.stream(file_index).await {
        Ok(s) => s,
        Err(err) => {
            warn!(torrent_id, file_index, "failed to open librqbit stream: {err:#}");
            return (StatusCode::INTERNAL_SERVER_ERROR, "stream unavailable").into_response();
        }
    };

    debug!(
        torrent_id,
        file_index,
        range = ?req_headers.get(header::RANGE),
        "serving torrent HTTP stream"
    );

    let (status, reader): (StatusCode, Box<dyn AsyncRead + Send + Unpin>) =
        if let Some((start, end_inclusive)) = range_spec {
            let content_len = end_inclusive - start + 1;
            if let Err(err) = file_stream.seek(SeekFrom::Start(start)).await {
                warn!(torrent_id, file_index, start, "seek failed: {err}");
                return (StatusCode::INTERNAL_SERVER_ERROR, "seek failed").into_response();
            }
            insert_content_length(&mut out_headers, content_len);
            insert_content_range(&mut out_headers, start, end_inclusive, total_len);
            (
                StatusCode::PARTIAL_CONTENT,
                Box::new(file_stream.take(content_len)),
            )
        } else {
            insert_content_length(&mut out_headers, total_len);
            (StatusCode::OK, Box::new(file_stream))
        };

    let body_stream = ReaderStream::with_capacity(reader, STREAM_READ_CAPACITY);
    (status, out_headers, Body::from_stream(body_stream)).into_response()
}

/// Parses a single RFC 7233 byte range (`bytes=start-end`, `bytes=start-`, or `bytes=-suffix`).
/// Returns `Ok(None)` if no Range header was sent, `Ok(Some((start, end_inclusive)))` if valid,
/// or `Err(())` if the range is unsatisfiable.
pub(crate) fn parse_single_range(
    headers: &HeaderMap,
    total_len: u64,
) -> std::result::Result<Option<(u64, u64)>, ()> {
    let Some(raw) = headers.get(header::RANGE) else {
        return Ok(None);
    };
    if total_len == 0 {
        return Err(());
    }
    let range_str = raw.to_str().map_err(|_| ())?;
    let parsed = parse_range_header(range_str).map_err(|_| ())?;
    let validated = parsed.validate(total_len).map_err(|_| ())?;
    let first = validated.first().ok_or(())?;
    Ok(Some((*first.start(), *first.end())))
}

fn insert_content_length(headers: &mut HeaderMap, len: u64) {
    if let Ok(val) = HeaderValue::from_str(&len.to_string()) {
        headers.insert(header::CONTENT_LENGTH, val);
    }
}

fn insert_content_range(headers: &mut HeaderMap, start: u64, end_inclusive: u64, total: u64) {
    if let Ok(val) = HeaderValue::from_str(&format!("bytes {start}-{end_inclusive}/{total}")) {
        headers.insert(header::CONTENT_RANGE, val);
    }
}

fn percent_encode_filename(name: &str) -> String {
    let mut out = String::with_capacity(name.len());
    for byte in name.bytes() {
        let is_unreserved = byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~');
        if is_unreserved {
            out.push(byte as char);
        } else {
            out.push_str(&format!("%{:02X}", byte));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_open_ended_and_suffix_ranges() {
        let mut h = HeaderMap::new();
        h.insert(header::RANGE, HeaderValue::from_static("bytes=0-1023"));
        assert_eq!(parse_single_range(&h, 10_000), Ok(Some((0, 1023))));

        h.insert(header::RANGE, HeaderValue::from_static("bytes=5000-"));
        assert_eq!(parse_single_range(&h, 10_000), Ok(Some((5000, 9999))));

        h.insert(header::RANGE, HeaderValue::from_static("bytes=-500"));
        assert_eq!(parse_single_range(&h, 10_000), Ok(Some((9500, 9999))));

        h.insert(header::RANGE, HeaderValue::from_static("bytes=10000-"));
        assert_eq!(parse_single_range(&h, 10_000), Err(()));
    }

    #[test]
    fn encodes_spaces_in_filename_for_vlc_url() {
        assert_eq!(
            percent_encode_filename("My Movie [1080p].mkv"),
            "My%20Movie%20%5B1080p%5D.mkv"
        );
    }
}
