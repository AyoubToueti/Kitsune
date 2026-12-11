use std::io::SeekFrom;
use std::sync::Arc;

use axum::body::Body;
use axum::extract::{Path, State};
use axum::http::{header, HeaderMap, HeaderValue, Method, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::Router;
use librqbit::api::TorrentIdOrHash;
use librqbit::Api;
use serde::Deserialize;
use tokio::io::{AsyncReadExt, AsyncSeekExt};
use tokio_util::io::ReaderStream;

use super::http_bridge::{mime_type_for_filename, BridgeStats};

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

#[derive(Clone)]
struct AppState {
    api: Api,
    stats: Arc<BridgeStats>,
}

pub fn router(api: Api, stats: Arc<BridgeStats>) -> Router {
    Router::new()
        .route("/", get(root))
        .route("/torrents/{id}/stream/{file_id}", get(stream).head(stream))
        .route(
            "/torrents/{id}/stream/{file_id}/{*filename}",
            get(stream).head(stream),
        )
        .with_state(AppState { api, stats })
}

async fn root() -> impl IntoResponse {
    (
        [(header::CONTENT_TYPE, "application/json")],
        r#"{"server":"kitsune","stream":"/torrents/{id}/stream/{file_idx}"}"#,
    )
}

async fn stream(
    State(app): State<AppState>,
    Path(path): Path<StreamPath>,
    method: Method,
    headers: HeaderMap,
) -> Response {
    app.stats.note_stream_request();
    match stream_response(&app.api, &path, &method, &headers).await {
        Ok(response) => response,
        Err((status, message)) => (status, message).into_response(),
    }
}

async fn stream_response(
    api: &Api,
    path: &StreamPath,
    method: &Method,
    headers: &HeaderMap,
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

    let content_type = match path.filename.as_deref() {
        Some(name) => mime_type_for_filename(name),
        None => api
            .torrent_file_mime_type(path.id, path.file_id)
            .unwrap_or("application/octet-stream"),
    };

    let mut response_headers = HeaderMap::new();
    response_headers.insert(header::ACCEPT_RANGES, HeaderValue::from_static("bytes"));
    response_headers.insert(
        header::CONTENT_TYPE,
        HeaderValue::from_str(content_type)
            .unwrap_or_else(|_| HeaderValue::from_static("application/octet-stream")),
    );
    response_headers.insert(
        "transferMode.dlna.org",
        HeaderValue::from_static("Streaming"),
    );
    response_headers.insert(
        "contentFeatures.dlna.org",
        HeaderValue::from_static(DLNA_CONTENT_FEATURES),
    );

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
