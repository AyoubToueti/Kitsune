//! Local HTTP bridge that serves torrent pieces to a video player.
//!
//! Rather than hand-rolling a piece-waiting, seek-aware byte server, this
//! mounts `librqbit`'s own HTTP API (`feature = "http-api"`), which already
//! streams with `Range` support and blocks on missing pieces. See the
//! upstream route:
//!
//! ```text
//! GET /torrents/{id_or_infohash}/stream/{file_idx}
//! ```
//!
//! The server is bound to loopback only, and runs read-only: torrents are
//! added through [`super::engine::TorrentEngine`], which holds the session
//! directly, so the HTTP surface never needs to mutate state. That keeps
//! torrent creation off the network even though the API would allow it.

use std::fmt::Write as _;
use std::net::SocketAddr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

use anyhow::{Context, Result};
use librqbit::http_api::{HttpApi, HttpApiOptions};
use librqbit::Api;
use librqbit_dualstack_sockets::TcpListener;
use tokio::net::TcpListener as TokioTcpListener;
use tokio::task::JoinHandle;

/// Port the stream server listens on by default.
///
/// Matches rqbit's own default so anyone testing with the `rqbit` CLI sees
/// the same URLs, and so the number is not a new invention to remember.
pub const DEFAULT_STREAM_PORT: u16 = 3030;

/// First port tried for the LAN cast bridge (DLNA and Chromecast).
///
/// A fixed range (rather than an ephemeral port) lets a firewall rule keep
/// working across restarts. The UI always shows the port that was actually
/// bound, so a fallback is visible rather than silent.
pub const DEFAULT_CAST_PORT: u16 = 49200;

/// How many consecutive ports the cast bridge tries before falling back.
pub const CAST_PORT_RANGE: u16 = 10;

/// Address the bridge binds to. Loopback only, never `0.0.0.0`.
pub fn bind_addr(port: u16) -> SocketAddr {
    SocketAddr::from(([127, 0, 0, 1], port))
}

/// Address the LAN cast bridge binds to.
pub fn lan_bind_addr(port: u16) -> SocketAddr {
    SocketAddr::from(([0, 0, 0, 0], port))
}

/// Build the URL a player should open for one file of one torrent.
///
/// Pure so the path shape can be asserted without starting a server; the
/// route is owned by librqbit and must match exactly.
pub fn stream_url(port: u16, torrent_id: usize, file_idx: usize) -> String {
    stream_url_for("127.0.0.1", port, torrent_id, file_idx, None)
}

/// Build a stream URL for a specific host and optional filename.
///
/// The filename is reduced to its basename and percent-encoded as one path
/// segment, so extension-sensitive renderers still see `.mkv`/`.mp4`.
pub fn stream_url_for(
    host: &str,
    port: u16,
    torrent_id: usize,
    file_idx: usize,
    filename: Option<&str>,
) -> String {
    let mut url = format!("http://{host}:{port}/torrents/{torrent_id}/stream/{file_idx}");

    if let Some(filename) = filename {
        let basename = filename.rsplit(['/', '\\']).next().unwrap_or(filename);
        if !basename.is_empty() {
            url.push('/');
            url.push_str(&encode_path_segment(basename));
        }
    }

    url
}

pub fn with_start_param(url: &str, start_secs: u64) -> String {
    let (base, query) = url.split_once('?').unwrap_or((url, ""));
    let mut parts: Vec<&str> = query
        .split('&')
        .filter(|part| !part.is_empty() && !part.starts_with("start="))
        .collect();
    let start = format!("start={start_secs}");
    parts.push(&start);
    format!("{base}?{}", parts.join("&"))
}

pub fn chromecast_stream_url_for(
    host: &str,
    port: u16,
    torrent_id: usize,
    file_idx: usize,
    start_secs: u64,
) -> String {
    chromecast_stream_url_for_audio(host, port, torrent_id, file_idx, start_secs, None)
}

pub fn chromecast_stream_url_for_audio(
    host: &str,
    port: u16,
    torrent_id: usize,
    file_idx: usize,
    start_secs: u64,
    audio_stream_index: Option<usize>,
) -> String {
    let mut url =
        format!("http://{host}:{port}/cast/chromecast/{torrent_id}/{file_idx}/stream.mp4");
    let mut query = Vec::new();
    if let Some(audio_stream_index) = audio_stream_index {
        query.push(format!("audio={audio_stream_index}"));
    }
    if start_secs > 0 {
        query.push(format!("start={start_secs}"));
    }
    if !query.is_empty() {
        url.push('?');
        url.push_str(&query.join("&"));
    }
    url
}

pub fn chromecast_subtitle_url_for(
    host: &str,
    port: u16,
    torrent_id: usize,
    video_file_idx: usize,
    start_secs: u64,
    subtitle_file_idx: usize,
) -> String {
    let mut url =
        format!("http://{host}:{port}/cast/chromecast/{torrent_id}/{video_file_idx}/subs.vtt");
    let mut query = vec![format!("file={subtitle_file_idx}")];
    if start_secs > 0 {
        query.push(format!("start={start_secs}"));
    }
    url.push('?');
    url.push_str(&query.join("&"));
    url
}

pub fn chromecast_embedded_subtitle_url_for(
    host: &str,
    port: u16,
    torrent_id: usize,
    video_file_idx: usize,
    start_secs: u64,
    stream_index: usize,
) -> String {
    let mut url =
        format!("http://{host}:{port}/cast/chromecast/{torrent_id}/{video_file_idx}/subs.vtt");
    let mut query = vec![format!("stream={stream_index}")];
    if start_secs > 0 {
        query.push(format!("start={start_secs}"));
    }
    url.push('?');
    url.push_str(&query.join("&"));
    url
}

/// Build a LAN-reachable stream URL for this machine.
pub fn lan_stream_url(
    port: u16,
    torrent_id: usize,
    file_idx: usize,
    filename: Option<&str>,
) -> Result<String> {
    let ip = super::lan::local_lan_ipv4()?;
    Ok(stream_url_for(
        &ip.to_string(),
        port,
        torrent_id,
        file_idx,
        filename,
    ))
}

/// The ports a cast attempt should try, skipping the ephemeral sentinel and
/// avoiding overflow at the top of the u16 range.
pub fn cast_port_candidates(start: u16, count: u16) -> Vec<u16> {
    if start == 0 {
        return vec![0];
    }

    let mut ports = Vec::with_capacity(usize::from(count));
    for offset in 0..count {
        let Some(port) = start.checked_add(offset) else {
            break;
        };
        ports.push(port);
    }
    ports
}

fn encode_path_segment(segment: &str) -> String {
    let mut encoded = String::with_capacity(segment.len());

    for byte in segment.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~') {
            encoded.push(char::from(byte));
        } else {
            let _ = write!(encoded, "%{byte:02X}");
        }
    }

    encoded
}

/// Content type for a filename, pinned for the containers DLNA renderers see.
pub fn mime_type_for_filename(filename: &str) -> &'static str {
    let extension = filename
        .rsplit('.')
        .next()
        .unwrap_or_default()
        .to_ascii_lowercase();

    match extension.as_str() {
        "mkv" => "video/x-matroska",
        "mp4" | "m4v" => "video/mp4",
        "mov" => "video/quicktime",
        "webm" => "video/webm",
        "avi" => "video/x-msvideo",
        "ts" | "m2ts" | "mts" => "video/mp2t",
        "wmv" => "video/x-ms-wmv",
        "flv" => "video/x-flv",
        "ogv" | "ogg" => "video/ogg",
        "mpg" | "mpeg" => "video/mpeg",
        "3gp" => "video/3gpp",
        _ => "application/octet-stream",
    }
}

/// Options for the bridge server.
///
/// Extracted so the security-relevant flags are asserted in tests rather
/// than buried in a call site.
pub fn bridge_options() -> HttpApiOptions {
    HttpApiOptions {
        // Serve streams only; never mutate torrent state over HTTP.
        read_only: true,
        // Explicit, even though read_only already implies no creation.
        allow_create: false,
        // No auth: the socket is loopback-only, so nothing off-machine can
        // reach it, and anything on-machine already has the files.
        basic_auth: None,
        ..Default::default()
    }
}

/// Counters exposed by the LAN bridge so a frontend can tell whether the
/// renderer ever reached us. This is the firewall check: no request after a
/// cast means the renderer could not connect, not that it rejected the file.
#[derive(Debug, Default)]
pub struct BridgeStats {
    stream_requests: AtomicU64,
}

impl BridgeStats {
    pub fn stream_requests(&self) -> u64 {
        self.stream_requests.load(Ordering::Relaxed)
    }

    pub fn note_stream_request(&self) {
        self.stream_requests.fetch_add(1, Ordering::Relaxed);
    }
}

/// A running bridge server.
pub struct HttpBridge {
    port: u16,
    stats: Arc<BridgeStats>,
    subtitle_cache: Arc<super::cast_server::SubtitleCache>,
    task: JoinHandle<()>,
}

impl HttpBridge {
    /// Bind the loopback listener and start serving.
    ///
    /// Must be called from within a Tokio runtime: the server future is
    /// spawned as a background task.
    ///
    /// Pass port `0` to let the OS pick a free port; read it back with
    /// [`HttpBridge::port`].
    pub async fn start(api: Api, port: u16) -> Result<Self> {
        let addr = bind_addr(port);

        let listener = TcpListener::bind_tcp(addr, Default::default())
            .with_context(|| format!("failed to bind stream server on {addr}"))?;

        // Read the port back from the listener rather than trusting the
        // request: passing 0 asks the OS to choose, and callers need the
        // real port in order to build stream URLs.
        let bound_port = listener.bind_addr().port();

        let server = HttpApi::new(api, Some(bridge_options()))
            // No UPnP router: nothing outside this machine should reach it.
            .make_http_api_and_run(listener, None);
        let stats = Arc::new(BridgeStats::default());

        // A failure here would otherwise vanish silently, so log it rather
        // than dropping the error.
        let task = tokio::spawn(async move {
            if let Err(err) = server.await {
                tracing::error!("stream server stopped: {err:#}");
            }
        });

        Ok(Self {
            port: bound_port,
            stats,
            subtitle_cache: Arc::new(super::cast_server::SubtitleCache::default()),
            task,
        })
    }

    /// Bind the cast-aware LAN listener and start serving.
    pub async fn start_on(api: Api, addr: SocketAddr) -> Result<Self> {
        let listener = TokioTcpListener::bind(addr)
            .await
            .with_context(|| format!("failed to bind cast stream server on {addr}"))?;
        let bound_port = listener
            .local_addr()
            .context("failed to read cast stream server address")?
            .port();
        let stats = Arc::new(BridgeStats::default());
        let subtitle_cache = Arc::new(super::cast_server::SubtitleCache::default());
        let app = super::cast_server::router(
            api,
            Arc::clone(&stats),
            bound_port,
            Arc::clone(&subtitle_cache),
        );

        let task = tokio::spawn(async move {
            if let Err(err) = axum::serve(listener, app).await {
                tracing::error!("cast stream server stopped: {err:#}");
            }
        });

        Ok(Self {
            port: bound_port,
            stats,
            subtitle_cache,
            task,
        })
    }

    /// Bind the cast-aware stream server to `0.0.0.0`.
    pub async fn start_lan(api: Api, port: u16) -> Result<Self> {
        Self::start_on(api, lan_bind_addr(port)).await
    }

    /// Try a fixed range of LAN ports, then fall back to an ephemeral port.
    ///
    /// The range is what makes a firewall rule durable. Falling back keeps
    /// casting working when every port is occupied, and the caller exposes the
    /// actual port so the reader can update the rule.
    pub async fn start_lan_range(api: Api, start: u16, count: u16) -> Result<Self> {
        let candidates = cast_port_candidates(start, count);
        let mut last_error = None;

        for port in candidates {
            match Self::start_lan(api.clone(), port).await {
                Ok(bridge) => return Ok(bridge),
                Err(err) => last_error = Some(err),
            }
        }

        tracing::warn!(
            "cast ports {start}-{} unavailable: {}; falling back to an ephemeral port",
            start.saturating_add(count.saturating_sub(1)),
            last_error
                .as_ref()
                .map(|err| format!("{err:#}"))
                .unwrap_or_else(|| "no candidate".to_string())
        );
        Self::start_lan(api, 0).await
    }

    /// Port the bridge is actually listening on.
    pub fn port(&self) -> u16 {
        self.port
    }

    /// Request counters for this bridge.
    pub fn stats(&self) -> Arc<BridgeStats> {
        Arc::clone(&self.stats)
    }

    pub fn subtitle_cache(&self) -> Arc<super::cast_server::SubtitleCache> {
        Arc::clone(&self.subtitle_cache)
    }

    /// Convenience: the URL to open for a given torrent file.
    pub fn url_for(&self, torrent_id: usize, file_idx: usize) -> String {
        stream_url(self.port, torrent_id, file_idx)
    }

    /// Convenience: a LAN-reachable URL for a given torrent file.
    pub fn lan_url_for(
        &self,
        torrent_id: usize,
        file_idx: usize,
        filename: Option<&str>,
    ) -> Result<String> {
        lan_stream_url(self.port, torrent_id, file_idx, filename)
    }

    /// Stop serving.
    ///
    /// Aborts the server task; the socket is released when the task drops.
    /// Takes `&self` because `JoinHandle::abort` does: the bridge is held
    /// behind an `Arc` by the player state, so a consuming method could not be
    /// called on a restart.
    pub fn shutdown(&self) {
        self.task.abort();
    }
}

/// Build an `Api` facade over a session.
pub fn api_for(session: Arc<librqbit::Session>) -> Api {
    // Both optional channels serve debug endpoints we do not expose:
    // RUST_LOG reloading and log-line streaming. A read-only loopback
    // bridge needs neither.
    Api::new(session, None, None)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stream_url_matches_the_librqbit_route() {
        assert_eq!(
            stream_url(3030, 7, 0),
            "http://127.0.0.1:3030/torrents/7/stream/0"
        );
    }

    #[test]
    fn stream_url_handles_multi_digit_indices() {
        assert_eq!(
            stream_url(8765, 123, 45),
            "http://127.0.0.1:8765/torrents/123/stream/45"
        );
    }

    #[test]
    fn stream_url_for_includes_an_encoded_filename() {
        assert_eq!(
            stream_url_for("192.168.1.50", 3030, 7, 3, Some("Show - 01 [1080p].mkv")),
            "http://192.168.1.50:3030/torrents/7/stream/3/Show%20-%2001%20%5B1080p%5D.mkv"
        );
    }

    #[test]
    fn stream_url_for_reduces_the_filename_to_its_basename() {
        assert_eq!(
            stream_url_for("10.0.0.2", 8080, 1, 0, Some("../episode.mkv")),
            "http://10.0.0.2:8080/torrents/1/stream/0/episode.mkv"
        );
    }

    #[test]
    fn stream_url_for_encodes_unicode_filenames() {
        assert_eq!(
            stream_url_for("10.0.0.2", 8080, 1, 0, Some("épisode.mkv")),
            "http://10.0.0.2:8080/torrents/1/stream/0/%C3%A9pisode.mkv"
        );
    }

    #[test]
    fn mime_types_cover_common_video_containers() {
        assert_eq!(mime_type_for_filename("a.MKV"), "video/x-matroska");
        assert_eq!(mime_type_for_filename("a.mp4"), "video/mp4");
        assert_eq!(mime_type_for_filename("a.m4v"), "video/mp4");
        assert_eq!(mime_type_for_filename("a.webm"), "video/webm");
        assert_eq!(mime_type_for_filename("a.ts"), "video/mp2t");
        assert_eq!(
            mime_type_for_filename("a.unknown"),
            "application/octet-stream"
        );
    }

    #[test]
    fn bind_addr_is_loopback_only() {
        let addr = bind_addr(3030);
        assert!(addr.ip().is_loopback(), "must not bind a public interface");
        assert_eq!(addr.port(), 3030);
    }

    #[test]
    fn lan_bind_addr_is_the_wildcard_address() {
        let addr = lan_bind_addr(3030);
        assert!(addr.ip().is_unspecified(), "the LAN bridge binds 0.0.0.0");
        assert_eq!(addr.port(), 3030);
    }

    #[test]
    fn bind_addr_refuses_wildcard_semantics() {
        // Guards against a future edit swapping 127.0.0.1 for 0.0.0.0.
        assert!(!bind_addr(3030).ip().is_unspecified());
    }

    #[test]
    fn default_port_matches_rqbit() {
        assert_eq!(DEFAULT_STREAM_PORT, 3030);
    }

    #[test]
    fn bridge_is_read_only() {
        assert!(bridge_options().read_only);
    }

    #[test]
    fn bridge_disallows_torrent_creation() {
        assert!(!bridge_options().allow_create);
    }

    #[test]
    fn with_start_replaces_an_existing_start() {
        assert_eq!(
            with_start_param("http://10.0.0.2:1/a?start=5&x=1", 9),
            "http://10.0.0.2:1/a?x=1&start=9"
        );
        assert_eq!(
            with_start_param("http://10.0.0.2:1/a", 9),
            "http://10.0.0.2:1/a?start=9"
        );
    }

    #[test]
    fn chromecast_urls_use_mp4_and_vtt_routes() {
        assert_eq!(
            chromecast_stream_url_for("192.168.1.5", 49200, 7, 2, 90),
            "http://192.168.1.5:49200/cast/chromecast/7/2/stream.mp4?start=90"
        );
        assert_eq!(
            chromecast_subtitle_url_for("192.168.1.5", 49200, 7, 2, 0, 3),
            "http://192.168.1.5:49200/cast/chromecast/7/2/subs.vtt?file=3"
        );
        assert_eq!(
            chromecast_embedded_subtitle_url_for("192.168.1.5", 49200, 7, 2, 0, 5),
            "http://192.168.1.5:49200/cast/chromecast/7/2/subs.vtt?stream=5"
        );
        assert_eq!(
            chromecast_stream_url_for_audio("192.168.1.5", 49200, 7, 2, 90, Some(3)),
            "http://192.168.1.5:49200/cast/chromecast/7/2/stream.mp4?audio=3&start=90"
        );
        assert_eq!(
            chromecast_stream_url_for_audio("192.168.1.5", 49200, 7, 2, 0, Some(3)),
            "http://192.168.1.5:49200/cast/chromecast/7/2/stream.mp4?audio=3"
        );
    }

    #[test]
    fn cast_port_candidates_are_sequential() {
        assert_eq!(cast_port_candidates(49200, 3), vec![49200, 49201, 49202]);
    }

    #[test]
    fn cast_port_candidates_handle_zero_and_overflow() {
        assert_eq!(cast_port_candidates(0, 10), vec![0]);
        assert_eq!(
            cast_port_candidates(u16::MAX - 1, 10),
            vec![u16::MAX - 1, u16::MAX]
        );
    }

    #[test]
    fn bridge_has_no_basic_auth() {
        assert!(bridge_options().basic_auth.is_none());
    }

    /// Starts a real listener and issues a real HTTP request against it.
    ///
    /// This is the end-to-end proof that the bridge actually serves: it
    /// would catch a wrong route, a failed bind, or a server that dies at
    /// startup, none of which the pure tests above can detect.
    ///
    /// Ignored by default because it binds a socket. Run with:
    /// `cargo test -- --ignored`
    #[tokio::test]
    #[ignore = "binds a socket; run explicitly"]
    async fn bridge_serves_http_and_shuts_down() {
        let dir = tempfile::tempdir().unwrap();
        let session = librqbit::Session::new(dir.path().to_path_buf())
            .await
            .expect("session should start");

        let api = api_for(session.clone());

        // Port 0 lets the OS pick a free port, avoiding collisions.
        let bridge = HttpBridge::start(api, 0)
            .await
            .expect("bridge should start");

        // The reported port must be the real one the OS chose, not 0, or
        // every stream URL built from it would be broken.
        let port = bridge.port();
        assert_ne!(port, 0, "should report the OS-assigned port");

        let url = format!("http://127.0.0.1:{port}/");
        let response = reqwest::get(&url)
            .await
            .expect("request to the bridge should succeed");

        assert!(
            response.status().is_success(),
            "bridge root should respond 2xx, got {}",
            response.status()
        );

        // The root endpoint lists the available API routes, so the body
        // should mention the streaming route we depend on.
        let body = response.text().await.expect("body should be readable");
        assert!(
            body.contains("stream"),
            "API listing should mention the stream route, got: {body}"
        );

        bridge.shutdown();
        session.stop().await;
    }
}
