//! Indexers loaded at runtime from WASM extensions.
//!
//! The module is treated as untrusted. It gets no WASI, a memory cap, a time
//! limit, and one way out: [`http_get`], restricted to its manifest's hosts.
//! Everything it returns is validated before it becomes a [`Release`].

use std::io::Read;
use std::net::IpAddr;
use std::path::Path;
use std::time::Duration;

use async_trait::async_trait;
use extism::{host_fn, CompiledPlugin, Plugin, PluginBuilder, UserData, PTR};
use kitsune_ext_api::{Manifest, RawRelease, API_VERSION};

use super::parse::parse_release;
use super::quality::parse_quality;
use super::traits::{Indexer, IndexerError};
use crate::torrent::build_magnet;
use crate::types::Release;

const CALL_TIMEOUT: Duration = Duration::from_secs(20);
const HTTP_TIMEOUT: Duration = Duration::from_secs(15);
/// 64 MiB, in 64 KiB WASM pages.
const MEMORY_PAGES: u32 = 1024;
const MAX_BODY: u64 = 5 * 1024 * 1024;
const MAX_REDIRECTS: usize = 5;
const MAX_RESULTS: usize = 500;

/// What the host function is allowed to reach.
#[derive(Clone)]
struct Policy {
    allowed_hosts: Vec<String>,
    /// Only for tests against a local mock server.
    allow_http: bool,
}

impl Policy {
    fn permits(&self, url: &url::Url) -> bool {
        let scheme_ok = url.scheme() == "https" || (self.allow_http && url.scheme() == "http");
        scheme_ok
            && url
                .host_str()
                .is_some_and(|host| self.allowed_hosts.iter().any(|a| a == host))
    }
}

/// GET `url`, following redirects by hand so every hop meets the policy.
fn http_get(policy: &Policy, url: &str) -> Result<String, extism::Error> {
    let agent: ureq::Agent = ureq::Agent::config_builder()
        .max_redirects(0)
        .max_redirects_will_error(false)
        .timeout_global(Some(HTTP_TIMEOUT))
        .build()
        .into();
    let mut url = url::Url::parse(url)?;

    for _ in 0..=MAX_REDIRECTS {
        if !policy.permits(&url) {
            return Err(extism::Error::msg(format!(
                "request to {url} is not allowed"
            )));
        }
        let response = agent.get(url.as_str()).call()?;
        if response.status().is_redirection() {
            let location = response
                .headers()
                .get("location")
                .and_then(|value| value.to_str().ok())
                .ok_or_else(|| extism::Error::msg("redirect without a location"))?;
            url = url.join(location)?;
            continue;
        }
        if !response.status().is_success() {
            return Err(extism::Error::msg(format!(
                "HTTP {}",
                response.status().as_u16()
            )));
        }
        let mut body = Vec::new();
        response
            .into_body()
            .into_reader()
            .take(MAX_BODY + 1)
            .read_to_end(&mut body)?;
        if body.len() as u64 > MAX_BODY {
            return Err(extism::Error::msg("response is too large"));
        }
        return Ok(String::from_utf8(body)?);
    }
    Err(extism::Error::msg("too many redirects"))
}

host_fn!(kitsune_http_get(state: Policy; url: String) -> String {
    let policy = {
        let state = state.get()?;
        let guard = state.lock().map_err(|_| extism::Error::msg("policy lock"))?;
        guard.clone()
    };
    http_get(&policy, &url)
});

/// One loaded extension.
pub struct WasmIndexer {
    id: String,
    allowed_hosts: Vec<String>,
    compiled: CompiledPlugin,
}

impl WasmIndexer {
    /// Load `manifest.json` and `extension.wasm` from `dir`.
    pub fn load(dir: &Path) -> Result<Self, String> {
        let text = std::fs::read_to_string(dir.join("manifest.json"))
            .map_err(|e| format!("manifest.json: {e}"))?;
        let manifest: Manifest =
            serde_json::from_str(&text).map_err(|e| format!("manifest.json: {e}"))?;
        validate(&manifest)?;
        let wasm = std::fs::read(dir.join("extension.wasm"))
            .map_err(|e| format!("extension.wasm: {e}"))?;
        Self::build(manifest, wasm, false)
    }

    /// Load without the host-name and HTTPS rules, for a local mock server.
    #[doc(hidden)]
    pub fn for_testing(manifest: Manifest, wasm: Vec<u8>) -> Result<Self, String> {
        Self::build(manifest, wasm, true)
    }

    fn build(manifest: Manifest, wasm: Vec<u8>, allow_http: bool) -> Result<Self, String> {
        let policy = Policy {
            allowed_hosts: manifest.allowed_hosts.clone(),
            allow_http,
        };
        let limits = extism::Manifest::new([extism::Wasm::data(wasm)])
            .with_memory_max(MEMORY_PAGES)
            .with_timeout(CALL_TIMEOUT)
            .with_config(manifest.config.clone().into_iter());
        let compiled = PluginBuilder::new(limits)
            .with_wasi(false)
            .with_function(
                "kitsune_http_get",
                [PTR],
                [PTR],
                UserData::new(policy),
                kitsune_http_get,
            )
            .compile()
            .map_err(|e| e.to_string())?;

        Ok(Self {
            id: manifest.id,
            allowed_hosts: manifest.allowed_hosts,
            compiled,
        })
    }
}

pub(super) fn validate(manifest: &Manifest) -> Result<(), String> {
    if manifest.api_version != API_VERSION {
        return Err(format!(
            "needs extension API {}, this app has {API_VERSION}",
            manifest.api_version
        ));
    }
    let id_ok = !manifest.id.is_empty()
        && manifest.id.len() <= 32
        && manifest
            .id
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-');
    if !id_ok {
        return Err(format!("invalid id {:?}", manifest.id));
    }
    // Public-looking names only: no wildcards, IP addresses or local names.
    for host in &manifest.allowed_hosts {
        let name_ok = host.contains('.')
            && !host.ends_with(".local")
            && !host.ends_with(".localhost")
            && host.parse::<IpAddr>().is_err()
            && host
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-' || b == b'.');
        if !name_ok {
            return Err(format!("host {host:?} is not allowed"));
        }
    }
    Ok(())
}

/// A tracker that cannot smuggle extra parameters into the magnet.
fn safe_tracker(tracker: &str) -> bool {
    ["udp://", "http://", "https://"]
        .iter()
        .any(|scheme| tracker.starts_with(scheme))
        && !tracker
            .chars()
            .any(|c| c == '&' || c == '#' || c.is_whitespace() || c.is_control())
}

/// Validate one raw result and derive everything the app derives itself.
fn to_release(id: &str, allowed_hosts: &[String], raw: RawRelease) -> Option<Release> {
    let hash = raw.info_hash.trim().to_ascii_lowercase();
    if raw.title.trim().is_empty() || raw.title.len() > 512 {
        return None;
    }
    if !hash.bytes().all(|b| b.is_ascii_alphanumeric()) {
        return None;
    }
    let mut uri = format!("magnet:?xt=urn:btih:{hash}");
    for tracker in raw.trackers.iter().filter(|t| safe_tracker(t)).take(20) {
        uri.push_str("&tr=");
        uri.push_str(tracker);
    }
    let magnet = build_magnet(
        &uri,
        Some(raw.title.clone()),
        raw.size_bytes,
        raw.seeders,
        raw.leechers,
    )
    .ok()?;

    // The app downloads this URL itself, so it meets the same host rule.
    let torrent_url = raw.torrent_url.filter(|candidate| {
        url::Url::parse(candidate).is_ok_and(|url| {
            matches!(url.scheme(), "http" | "https")
                && url
                    .host_str()
                    .is_some_and(|host| allowed_hosts.iter().any(|a| a == host))
        })
    });
    let quality = parse_quality(&raw.title);

    Some(Release {
        parsed: parse_release(&raw.title),
        title: raw.title,
        indexer: id.to_string(),
        sources: Vec::new(),
        magnet_uri: magnet.uri,
        torrent_url,
        info_hash: magnet.info_hash,
        size_bytes: magnet.size_bytes,
        seeders: magnet.seeders,
        leechers: magnet.leechers,
        published_at: raw.published_at,
        resolution: quality.resolution,
        source: quality.source,
        remux: quality.remux,
        trusted: raw.trusted,
        score: 0,
    })
}

#[async_trait]
impl Indexer for WasmIndexer {
    fn name(&self) -> &str {
        &self.id
    }

    async fn search(&self, query: &str) -> Result<Vec<Release>, IndexerError> {
        let query = query.trim().to_string();
        if query.is_empty() {
            return Err(IndexerError::InvalidQuery("empty search query".into()));
        }
        let compiled = self.compiled.clone();
        // WASM and its HTTP call both block, so keep them off the async workers.
        let json = tokio::task::spawn_blocking(move || {
            // A fresh instance per call, so one failure leaves no state behind.
            let mut plugin = Plugin::new_from_compiled(&compiled)?;
            plugin.call::<&str, String>("search", &query)
        })
        .await
        .map_err(|e| IndexerError::Transport(e.to_string()))?
        .map_err(|e| IndexerError::Transport(e.to_string()))?;

        let raw: Vec<RawRelease> =
            serde_json::from_str(&json).map_err(|e| IndexerError::Decode(e.to_string()))?;
        Ok(raw
            .into_iter()
            .take(MAX_RESULTS)
            .filter_map(|item| to_release(&self.id, &self.allowed_hosts, item))
            .collect())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const HASH: &str = "cab507494d02ebb1178b38f2e9d7be299c86b862";

    fn raw() -> RawRelease {
        RawRelease {
            title: "[G] Show - 05 [1080p]".into(),
            info_hash: HASH.into(),
            ..RawRelease::default()
        }
    }

    fn hosts() -> Vec<String> {
        vec!["example.org".into()]
    }

    fn manifest(host: &str) -> Manifest {
        Manifest {
            id: "demo".into(),
            name: "Demo".into(),
            version: "1".into(),
            api_version: API_VERSION,
            allowed_hosts: vec![host.into()],
            config: Default::default(),
        }
    }

    #[test]
    fn manifest_rejects_local_and_wildcard_hosts() {
        assert!(validate(&manifest("example.org")).is_ok());
        for bad in [
            "*",
            "*.example.org",
            "127.0.0.1",
            "localhost",
            "nas.local",
            "::1",
        ] {
            assert!(validate(&manifest(bad)).is_err(), "{bad} was accepted");
        }
    }

    #[test]
    fn manifest_rejects_another_api_version() {
        let mut other = manifest("example.org");
        other.api_version = API_VERSION + 1;
        assert!(validate(&other).is_err());
    }

    #[test]
    fn a_torrent_url_off_the_allowlist_is_dropped() {
        let mut item = raw();
        item.torrent_url = Some("http://192.168.1.1/admin".into());
        let release = to_release("demo", &hosts(), item).expect("still playable");
        assert_eq!(release.torrent_url, None);
        assert_eq!(release.indexer, "demo");
    }

    #[test]
    fn a_tracker_cannot_add_magnet_parameters() {
        let mut item = raw();
        item.trackers = vec![
            "udp://ok.test:80/announce".into(),
            "udp://bad.test&xs=http://evil.test".into(),
            "file:///etc/passwd".into(),
        ];
        let release = to_release("demo", &hosts(), item).expect("release");
        assert_eq!(
            release.magnet_uri,
            format!("magnet:?xt=urn:btih:{HASH}&tr=udp://ok.test:80/announce")
        );
    }

    #[test]
    fn a_bad_info_hash_is_skipped() {
        let mut item = raw();
        item.info_hash = "nope&tr=x".into();
        assert!(to_release("demo", &hosts(), item).is_none());
    }

    #[tokio::test]
    async fn a_redirect_off_the_allowlist_is_refused() {
        use wiremock::{matchers::method, Mock, MockServer, ResponseTemplate};

        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .respond_with(
                ResponseTemplate::new(302).insert_header("location", "http://localhost:9/x"),
            )
            .mount(&server)
            .await;
        let policy = Policy {
            allowed_hosts: vec!["127.0.0.1".into()],
            allow_http: true,
        };
        let url = server.uri();
        let result = tokio::task::spawn_blocking(move || http_get(&policy, &url))
            .await
            .unwrap();
        assert!(result.unwrap_err().to_string().contains("not allowed"));
    }
}
