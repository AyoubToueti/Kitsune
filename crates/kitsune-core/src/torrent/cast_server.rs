use std::collections::HashMap;
use std::io::SeekFrom;
use std::sync::Arc;

use axum::body::Body;
use axum::extract::{Path, Query, State};
use axum::http::{header, HeaderMap, HeaderValue, Method, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::Router;
use librqbit::api::TorrentIdOrHash;
use librqbit::Api;
use parking_lot::RwLock;
use serde::Deserialize;
use tokio::io::{AsyncReadExt, AsyncSeekExt};
use tokio_util::io::ReaderStream;

use super::ffmpeg;
use super::http_bridge::{mime_type_for_filename, BridgeStats};
use super::pacing::{Pacer, Role};

const READ_CHUNK_BYTES: usize = 64 * 1024;
const DLNA_CONTENT_FEATURES: &str =
    "DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000";

#[derive(Deserialize)]
struct StreamPath {
    id: TorrentIdOrHash,
    file_id: usize,
    #[serde(rename = "filename")]
    filename: Option<String>,
}

#[derive(Deserialize)]
struct ChromecastPath {
    id: TorrentIdOrHash,
    file_id: usize,
}

#[derive(Default, Deserialize)]
struct PaceQuery {
    pace: Option<Role>,
}

#[derive(Default, Deserialize)]
struct ChromecastQuery {
    start: Option<u64>,
    file: Option<usize>,
    stream: Option<usize>,
    audio: Option<usize>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SubtitleCacheKey {
    Embedded {
        torrent_id: usize,
        video_file_id: usize,
        stream_index: usize,
    },
    External {
        torrent_id: usize,
        video_file_id: usize,
        subtitle_file_idx: usize,
        start_secs: u64,
    },
}

#[derive(Debug, Default)]
pub struct SubtitleCache {
    entries: RwLock<HashMap<SubtitleCacheKey, Arc<[u8]>>>,
}

impl SubtitleCache {
    pub fn insert(&self, key: SubtitleCacheKey, bytes: Vec<u8>) {
        self.entries.write().insert(key, Arc::from(bytes));
    }

    pub fn get(&self, key: SubtitleCacheKey) -> Option<Arc<[u8]>> {
        self.entries.read().get(&key).cloned()
    }
}

#[derive(Clone)]
struct AppState {
    api: Api,
    stats: Arc<BridgeStats>,
    port: u16,
    subtitle_cache: Arc<SubtitleCache>,
    pacer: Pacer,
}

pub fn router(
    api: Api,
    stats: Arc<BridgeStats>,
    port: u16,
    subtitle_cache: Arc<SubtitleCache>,
) -> Router {
    Router::new()
        .route("/", get(root))
        .route("/torrents/{id}/stream/{file_id}", get(stream).head(stream))
        .route(
            "/torrents/{id}/stream/{file_id}/{*filename}",
            get(stream).head(stream),
        )
        .route(
            "/cast/chromecast/{id}/{file_id}/stream.mp4",
            get(chromecast_stream).head(chromecast_stream),
        )
        .route(
            "/cast/chromecast/{id}/{file_id}/subs.vtt",
            get(chromecast_subtitle).head(chromecast_subtitle),
        )
        .with_state(AppState {
            api,
            stats,
            port,
            subtitle_cache,
            pacer: Pacer::default(),
        })
}

async fn root() -> impl IntoResponse {
    (
        [(header::CONTENT_TYPE, "application/json")],
        r#"{"server":"kitsune","stream":"/torrents/{id}/stream/{file_idx}","chromecast":"/cast/chromecast/{id}/{file_idx}/stream.mp4"}"#,
    )
}

async fn stream(
    State(app): State<AppState>,
    Path(path): Path<StreamPath>,
    Query(query): Query<PaceQuery>,
    method: Method,
    headers: HeaderMap,
) -> Response {
    app.stats.note_stream_request();
    let pace = query.pace.map(|role| (&app.pacer, role));
    match stream_response(&app.api, &path, &method, &headers, None, true, pace).await {
        Ok(response) => response,
        Err((status, message)) => (status, message).into_response(),
    }
}

async fn chromecast_stream(
    State(app): State<AppState>,
    Path(path): Path<ChromecastPath>,
    Query(query): Query<ChromecastQuery>,
    method: Method,
    headers: HeaderMap,
) -> Response {
    let start = query.start.unwrap_or(0);
    chromecast_stream_impl(
        app,
        path.id,
        path.file_id,
        start,
        query.audio,
        method,
        headers,
    )
    .await
}

async fn chromecast_stream_impl(
    app: AppState,
    id: TorrentIdOrHash,
    file_id: usize,
    start: u64,
    audio_stream_index: Option<usize>,
    method: Method,
    headers: HeaderMap,
) -> Response {
    app.stats.note_stream_request();

    if method == Method::HEAD {
        return (
            StatusCode::OK,
            [
                (header::CONTENT_TYPE, "video/mp4"),
                (header::ACCEPT_RANGES, "bytes"),
            ],
        )
            .into_response();
    }

    let Some(torrent_id) = torrent_id(id) else {
        return (
            StatusCode::BAD_REQUEST,
            "Chromecast routes require a numeric torrent id",
        )
            .into_response();
    };
    let filename = file_name(&app.api, id, file_id).unwrap_or_default();
    let source = ffmpeg::source_url(app.port, torrent_id, file_id);
    app.pacer.reset((torrent_id, file_id));
    tracing::info!(
        torrent = torrent_id,
        file = file_id,
        start,
        audio = ?audio_stream_index,
        filename = %filename,
        "chromecast stream request"
    );
    let probe = match ffmpeg::probe_url(&source).await {
        Ok(probe) => probe,
        Err(err) => {
            tracing::warn!(
                torrent = torrent_id,
                file = file_id,
                start,
                "chromecast stream probe failed: {err:#}"
            );
            return (
                StatusCode::INTERNAL_SERVER_ERROR,
                format!("failed to probe media: {err:#}"),
            )
                .into_response();
        }
    };
    let audio_tracks = ffmpeg::collect_audio_tracks(&probe);
    let default_audio = ffmpeg::default_audio_track(&audio_tracks);
    let mode = match ffmpeg::chromecast_mode_with_audio(&probe, &filename, default_audio) {
        Ok(mode) => mode,
        Err(err) => {
            tracing::warn!(
                torrent = torrent_id,
                file = file_id,
                video = ?probe.video_codec,
                audio = ?probe.audio_codec,
                "chromecast stream rejected: {err:#}"
            );
            return (StatusCode::UNSUPPORTED_MEDIA_TYPE, format!("{err:#}")).into_response();
        }
    };
    tracing::info!(
        torrent = torrent_id,
        file = file_id,
        start,
        ?mode,
        duration = ?probe.duration_secs,
        "chromecast stream probe accepted"
    );

    if mode == ffmpeg::ChromecastMode::Direct && start == 0 && audio_stream_index.is_none() {
        let path = StreamPath {
            id: id,
            file_id: file_id,
            filename: Some(filename),
        };
        let pace = Some((&app.pacer, Role::Lead));
        return match stream_response(
            &app.api,
            &path,
            &method,
            &headers,
            Some("video/mp4"),
            false,
            pace,
        )
        .await
        {
            Ok(response) => response,
            Err((status, message)) => (status, message).into_response(),
        };
    }

    let video_source = format!("{source}?pace=lead");
    match ffmpeg::remux_body_for_audio(&video_source, start, audio_stream_index) {
        Ok(body) => {
            tracing::info!(
                torrent = torrent_id,
                file = file_id,
                start,
                audio = ?audio_stream_index,
                "chromecast remux started"
            );
            (
                StatusCode::OK,
                [
                    (header::CONTENT_TYPE, "video/mp4"),
                    (header::CACHE_CONTROL, "no-store"),
                ],
                body,
            )
                .into_response()
        }
        Err(err) => {
            tracing::warn!(
                torrent = torrent_id,
                file = file_id,
                start,
                "chromecast remux failed to start: {err:#}"
            );
            (
                StatusCode::INTERNAL_SERVER_ERROR,
                format!("failed to start remux: {err:#}"),
            )
                .into_response()
        }
    }
}

async fn chromecast_subtitle(
    State(app): State<AppState>,
    Path(path): Path<ChromecastPath>,
    Query(query): Query<ChromecastQuery>,
    method: Method,
) -> Response {
    app.stats.note_stream_request();

    let Some(torrent_id) = torrent_id(path.id) else {
        return (
            StatusCode::BAD_REQUEST,
            "Chromecast routes require a numeric torrent id",
        )
            .into_response();
    };
    let start = query.start.unwrap_or(0);
    let key = if let Some(stream_index) = query.stream {
        SubtitleCacheKey::Embedded {
            torrent_id,
            video_file_id: path.file_id,
            stream_index,
        }
    } else if let Some(subtitle_file_idx) = query.file {
        SubtitleCacheKey::External {
            torrent_id,
            video_file_id: path.file_id,
            subtitle_file_idx,
            start_secs: start,
        }
    } else {
        return (
            StatusCode::BAD_REQUEST,
            "Chromecast subtitles require ?stream=<embedded_idx> or ?file=<sidecar_idx>",
        )
            .into_response();
    };

    let mut response_headers = HeaderMap::new();
    response_headers.insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("text/vtt; charset=utf-8"),
    );
    response_headers.insert(
        header::ACCESS_CONTROL_ALLOW_ORIGIN,
        HeaderValue::from_static("*"),
    );
    response_headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));

    if method == Method::HEAD {
        return (StatusCode::OK, response_headers).into_response();
    }

    if let Some(bytes) = app.subtitle_cache.get(key) {
        tracing::info!(
            stream = query.stream,
            file = query.file,
            start,
            bytes = bytes.len(),
            "chromecast subtitle served from cache"
        );
        response_headers.insert(
            header::CONTENT_LENGTH,
            header_value(&bytes.len().to_string()),
        );
        return (StatusCode::OK, response_headers, Body::from(bytes.to_vec())).into_response();
    }

    let (source, stream_index) = match key {
        SubtitleCacheKey::Embedded { stream_index, .. } => (
            format!(
                "{}?pace=follow",
                ffmpeg::source_url(app.port, torrent_id, path.file_id)
            ),
            stream_index,
        ),
        SubtitleCacheKey::External {
            subtitle_file_idx, ..
        } => (
            ffmpeg::source_url(app.port, torrent_id, subtitle_file_idx),
            0,
        ),
    };
    tracing::info!(
        stream = query.stream,
        file = query.file,
        start,
        "chromecast subtitle conversion requested"
    );

    let video_source = ffmpeg::source_url(app.port, torrent_id, path.file_id);
    let start_at = ffmpeg::keyframe_before(&video_source, start).await;

    if matches!(key, SubtitleCacheKey::Embedded { .. }) {
        return match ffmpeg::subtitle_body(&source, stream_index, start_at) {
            Ok(body) => (StatusCode::OK, response_headers, body).into_response(),
            Err(err) => {
                tracing::warn!(
                    stream = query.stream,
                    "chromecast embedded subtitle conversion failed: {err:#}"
                );
                (
                    StatusCode::INTERNAL_SERVER_ERROR,
                    format!("failed to extract subtitles: {err:#}"),
                )
                    .into_response()
            }
        };
    }

    match ffmpeg::extract_subtitle(&source, stream_index, start_at).await {
        Ok(bytes) => {
            app.subtitle_cache.insert(key, bytes.clone());
            response_headers.insert(
                header::CONTENT_LENGTH,
                header_value(&bytes.len().to_string()),
            );
            (StatusCode::OK, response_headers, Body::from(bytes)).into_response()
        }
        Err(err) => {
            tracing::warn!(
                stream = query.stream,
                file = query.file,
                "chromecast subtitle extraction failed: {err:#}"
            );
            (
                StatusCode::INTERNAL_SERVER_ERROR,
                format!("failed to extract subtitles: {err:#}"),
            )
                .into_response()
        }
    }
}

fn torrent_id(id: TorrentIdOrHash) -> Option<usize> {
    match id {
        TorrentIdOrHash::Id(id) => Some(id),
        TorrentIdOrHash::Hash(_) => None,
    }
}

fn file_name(api: &Api, id: TorrentIdOrHash, file_idx: usize) -> Option<String> {
    api.api_torrent_details(id)
        .ok()?
        .files?
        .get(file_idx)
        .map(|file| file.name.clone())
}

async fn stream_response(
    api: &Api,
    path: &StreamPath,
    method: &Method,
    headers: &HeaderMap,
    content_type_override: Option<&str>,
    dlna: bool,
    pace: Option<(&Pacer, Role)>,
) -> Result<Response, (StatusCode, String)> {
    let mut stream = api.api_stream(path.id, path.file_id).await.map_err(|err| {
        (
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("failed to open stream: {err:#}"),
        )
    })?;

    let file_len = stream.len();
    let range_header = headers
        .get(header::RANGE)
        .and_then(|value| value.to_str().ok());
    let range = resolve_range(range_header, file_len).map_err(|()| {
        (
            StatusCode::RANGE_NOT_SATISFIABLE,
            format!("range not satisfiable: {range_header:?}"),
        )
    })?;

    let content_type = content_type_override.unwrap_or_else(|| match path.filename.as_deref() {
        Some(name) => mime_type_for_filename(name),
        None => api
            .torrent_file_mime_type(path.id, path.file_id)
            .unwrap_or("application/octet-stream"),
    });

    let mut response_headers = HeaderMap::new();
    response_headers.insert(header::ACCEPT_RANGES, HeaderValue::from_static("bytes"));
    response_headers.insert(
        header::CONTENT_TYPE,
        HeaderValue::from_str(content_type)
            .unwrap_or_else(|_| HeaderValue::from_static("application/octet-stream")),
    );
    if dlna {
        response_headers.insert(
            "transferMode.dlna.org",
            HeaderValue::from_static("Streaming"),
        );
        response_headers.insert(
            "contentFeatures.dlna.org",
            HeaderValue::from_static(DLNA_CONTENT_FEATURES),
        );
    } else {
        response_headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    }

    let (status, start, length) = match range {
        None => (StatusCode::OK, 0, file_len),
        Some((start, length)) => {
            let end = start + length - 1;
            response_headers.insert(
                header::CONTENT_RANGE,
                header_value(&format!("bytes {start}-{end}/{file_len}")),
            );
            (StatusCode::PARTIAL_CONTENT, start, length)
        }
    };

    response_headers.insert(header::CONTENT_LENGTH, header_value(&length.to_string()));

    if method == Method::HEAD {
        return Ok((status, response_headers).into_response());
    }

    if start > 0 {
        stream
            .seek(SeekFrom::Start(start))
            .await
            .map_err(|err| (StatusCode::INTERNAL_SERVER_ERROR, err.to_string()))?;
    }

    if let (Some((pacer, role)), Some(torrent_id)) = (pace, torrent_id(path.id)) {
        let body = pacer.body(
            (torrent_id, path.file_id),
            role,
            stream.take(length),
            start,
            file_len,
            READ_CHUNK_BYTES,
        );
        return Ok((status, response_headers, body).into_response());
    }

    if range.is_some() {
        let limited = stream.take(length);
        return Ok((
            status,
            response_headers,
            Body::from_stream(ReaderStream::with_capacity(limited, READ_CHUNK_BYTES)),
        )
            .into_response());
    }

    Ok((
        status,
        response_headers,
        Body::from_stream(ReaderStream::with_capacity(stream, READ_CHUNK_BYTES)),
    )
        .into_response())
}

fn header_value(value: &str) -> HeaderValue {
    HeaderValue::from_str(value).unwrap_or_else(|_| HeaderValue::from_static("0"))
}

fn resolve_range(header: Option<&str>, file_len: u64) -> Result<Option<(u64, u64)>, ()> {
    let Some(header) = header else {
        return Ok(None);
    };

    let spec = header
        .trim()
        .strip_prefix("bytes=")
        .ok_or(())?
        .split(',')
        .next()
        .ok_or(())?
        .trim();

    let (start, end) = spec.split_once('-').ok_or(())?;

    if start.is_empty() {
        let suffix = end.parse::<u64>().map_err(|_| ())?;
        if suffix == 0 || file_len == 0 {
            return Err(());
        }
        let length = suffix.min(file_len);
        return Ok(Some((file_len - length, length)));
    }

    let start = start.parse::<u64>().map_err(|_| ())?;
    if start >= file_len {
        return Err(());
    }

    let length = if end.is_empty() {
        file_len - start
    } else {
        let end = end.parse::<u64>().map_err(|_| ())?;
        if end < start {
            return Err(());
        }
        end.min(file_len - 1) - start + 1
    };

    Ok(Some((start, length)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn no_range_requests_the_whole_file() {
        assert_eq!(resolve_range(None, 100), Ok(None));
    }

    #[test]
    fn resolves_open_ended_ranges() {
        assert_eq!(resolve_range(Some("bytes=10-"), 100), Ok(Some((10, 90))));
        assert_eq!(resolve_range(Some("bytes=0-"), 100), Ok(Some((0, 100))));
    }

    #[test]
    fn resolves_closed_ranges() {
        assert_eq!(resolve_range(Some("bytes=10-19"), 100), Ok(Some((10, 10))));
        assert_eq!(resolve_range(Some("bytes=90-200"), 100), Ok(Some((90, 10))));
    }

    #[test]
    fn resolves_suffix_ranges() {
        assert_eq!(resolve_range(Some("bytes=-20"), 100), Ok(Some((80, 20))));
        assert_eq!(resolve_range(Some("bytes=-200"), 100), Ok(Some((0, 100))));
    }

    #[test]
    fn rejects_invalid_ranges() {
        assert_eq!(resolve_range(Some("items=0-1"), 100), Err(()));
        assert_eq!(resolve_range(Some("bytes=100-"), 100), Err(()));
        assert_eq!(resolve_range(Some("bytes=20-10"), 100), Err(()));
        assert_eq!(resolve_range(Some("bytes=-0"), 100), Err(()));
        assert_eq!(resolve_range(Some("bytes=-1"), 0), Err(()));
        assert_eq!(resolve_range(Some("bytes=a-b"), 100), Err(()));
    }
}
