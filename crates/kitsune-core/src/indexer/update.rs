//! Installing and updating extensions from a published [`Index`].
//!
//! The index is trusted as much as the server it comes from: the hash shows a
//! download matches the index, not who wrote it. That is why the app has one
//! fixed index, fetched over HTTPS.

use std::path::Path;
use std::time::Duration;

use kitsune_ext_api::{Index, IndexEntry, Manifest};
use semver::Version;
use sha2::{Digest, Sha256};

use super::manage::{folders, State, BUILT_IN};
use super::wasm::{validate, WasmIndexer};

/// The `extensions` pre-release on the app's repository.
pub const DEFAULT_INDEX_URL: &str =
    "https://github.com/AyoubToueti/Kitsune/releases/download/extensions/index.json";

/// Set to another index URL, or to `off` to disable updates.
pub const INDEX_ENV: &str = "KITSUNE_EXTENSION_INDEX";

const MAX_INDEX: usize = 256 * 1024;
const MAX_WASM: usize = 10 * 1024 * 1024;

/// The index to use, or `None` when updates are switched off.
pub fn index_url() -> Option<String> {
    match std::env::var(INDEX_ENV) {
        Ok(value) if value == "off" => None,
        Ok(value) if !value.is_empty() => Some(value),
        _ => Some(DEFAULT_INDEX_URL.to_string()),
    }
}

fn client(https_only: bool) -> Result<reqwest::Client, String> {
    reqwest::Client::builder()
        // Also applies to redirects, which GitHub's downloads rely on.
        .https_only(https_only)
        .timeout(Duration::from_secs(60))
        .build()
        .map_err(|e| e.to_string())
}

/// Tests serve the index from a local plain-HTTP mock.
const HTTPS_ONLY: bool = !cfg!(test);

/// Read the published index.
pub(super) async fn fetch_index(index_url: &str) -> Result<Vec<IndexEntry>, String> {
    let bytes = fetch(&client(HTTPS_ONLY)?, index_url, MAX_INDEX).await?;
    let index: Index = serde_json::from_slice(&bytes).map_err(|e| format!("bad index: {e}"))?;
    Ok(index.extensions)
}

/// Bring installed extensions up to date, and install the built-in's
/// replacement unless the reader removed it. Anything else waits to be picked.
///
/// One bad entry is logged and skipped. Returns the ids that changed.
pub(super) async fn update_installed(dir: &Path, entries: &[IndexEntry]) -> Vec<String> {
    let removed = State::read(dir).removed;
    let installed: Vec<String> = folders(dir).iter().map(|f| f.id()).collect();
    let mut updated = Vec::new();
    for entry in entries {
        let id = &entry.manifest.id;
        if !installed.contains(id) && (id != BUILT_IN || removed.contains(id)) {
            continue;
        }
        match install(dir, entry).await {
            Ok(true) => updated.push(id.clone()),
            Ok(false) => {}
            Err(error) => tracing::warn!("extension {id} not updated: {error}"),
        }
    }
    updated
}

async fn fetch(client: &reqwest::Client, url: &str, max: usize) -> Result<Vec<u8>, String> {
    let mut response = client
        .get(url)
        .send()
        .await
        .and_then(reqwest::Response::error_for_status)
        .map_err(|e| e.to_string())?;
    let mut body = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|e| e.to_string())? {
        if body.len() + chunk.len() > max {
            return Err(format!("{url} is larger than {max} bytes"));
        }
        body.extend_from_slice(&chunk);
    }
    Ok(body)
}

fn installed_version(folder: &Path) -> Option<Version> {
    // A folder without its module counts as not installed, so it is repaired.
    if !folder.join("extension.wasm").is_file() {
        return None;
    }
    let text = std::fs::read_to_string(folder.join("manifest.json")).ok()?;
    let manifest: Manifest = serde_json::from_str(&text).ok()?;
    Version::parse(&manifest.version).ok()
}

/// Install or upgrade one entry. `false` when it is already current.
pub(super) async fn install(dir: &Path, entry: &IndexEntry) -> Result<bool, String> {
    let manifest = &entry.manifest;
    // Before the id is used in a path.
    validate(manifest)?;
    let version = Version::parse(&manifest.version).map_err(|e| format!("version: {e}"))?;
    // Update in place, whatever the reader named the folder.
    let target = folders(dir)
        .into_iter()
        .find(|f| f.id() == manifest.id)
        .map_or_else(|| dir.join(&manifest.id), |f| f.path);
    // A version that no longer loads is downloaded again.
    if installed_version(&target).is_some_and(|installed| installed >= version)
        && WasmIndexer::load(&target).is_ok()
    {
        return Ok(false);
    }

    let wasm = fetch(&client(HTTPS_ONLY)?, &entry.url, MAX_WASM).await?;
    if !hex::encode(Sha256::digest(&wasm)).eq_ignore_ascii_case(&entry.sha256) {
        return Err("the download does not match its SHA-256".into());
    }

    // Build beside the target and load it before replacing anything. Folders
    // starting with `.` are never loaded as extensions.
    let staged = dir.join(format!(".{}.new", manifest.id));
    let old = dir.join(format!(".{}.old", manifest.id));
    let _ = std::fs::remove_dir_all(&staged);
    let _ = std::fs::remove_dir_all(&old);
    let written = (|| {
        std::fs::create_dir_all(&staged)?;
        std::fs::write(staged.join("extension.wasm"), &wasm)?;
        let text = serde_json::to_string_pretty(manifest)?;
        std::fs::write(staged.join("manifest.json"), text)
    })();
    written.map_err(|e: std::io::Error| e.to_string())?;
    if let Err(error) = WasmIndexer::load(&staged) {
        let _ = std::fs::remove_dir_all(&staged);
        return Err(error);
    }

    if target.exists() {
        std::fs::rename(&target, &old).map_err(|e| e.to_string())?;
    }
    if let Err(error) = std::fs::rename(&staged, &target) {
        // Put the working version back.
        let _ = std::fs::rename(&old, &target);
        return Err(error.to_string());
    }
    let _ = std::fs::remove_dir_all(&old);
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;
    use kitsune_ext_api::API_VERSION;
    use wiremock::matchers::path;
    use wiremock::{Mock, MockServer, ResponseTemplate};

    /// The smallest valid module. Enough to compile; it is never called.
    const WASM: &[u8] = b"\0asm\x01\0\0\0";

    fn entry(server: &MockServer, id: &str, version: &str) -> IndexEntry {
        IndexEntry {
            manifest: Manifest {
                id: id.into(),
                name: "Demo".into(),
                version: version.into(),
                api_version: API_VERSION,
                allowed_hosts: vec!["example.org".into()],
                config: Default::default(),
            },
            url: format!("{}/demo.wasm", server.uri()),
            sha256: hex::encode(Sha256::digest(WASM)),
        }
    }

    async fn publish(server: &MockServer, entries: Vec<IndexEntry>) -> String {
        server.reset().await;
        Mock::given(path("/index.json"))
            .respond_with(ResponseTemplate::new(200).set_body_json(Index {
                extensions: entries,
            }))
            .mount(server)
            .await;
        Mock::given(path("/demo.wasm"))
            .respond_with(ResponseTemplate::new(200).set_body_bytes(WASM))
            .mount(server)
            .await;
        format!("{}/index.json", server.uri())
    }

    async fn entries(server: &MockServer, entry: IndexEntry) -> Vec<IndexEntry> {
        let url = publish(server, vec![entry]).await;
        fetch_index(&url).await.unwrap()
    }

    #[tokio::test]
    async fn only_moves_forward() {
        let server = MockServer::start().await;
        let dir = tempfile::tempdir().unwrap();

        for (version, changed) in [
            ("1.0.0", true),
            ("1.0.0", false),
            ("1.10.0", true),
            ("1.9.0", false),
        ] {
            let list = entries(&server, entry(&server, "demo", version)).await;
            assert_eq!(
                install(dir.path(), &list[0]).await,
                Ok(changed),
                "at {version}"
            );
        }
        assert_eq!(
            installed_version(&dir.path().join("demo")),
            Some(Version::new(1, 10, 0))
        );
    }

    #[tokio::test]
    async fn updates_never_add_what_was_not_picked_or_was_removed() {
        let server = MockServer::start().await;
        let dir = tempfile::tempdir().unwrap();

        let other = entries(&server, entry(&server, "demo", "1.0.0")).await;
        assert!(update_installed(dir.path(), &other).await.is_empty());

        let nyaa = entries(&server, entry(&server, "nyaa", "1.0.0")).await;
        let mut state = State::default();
        state.removed.insert("nyaa".into());
        state.write(dir.path()).unwrap();
        assert!(update_installed(dir.path(), &nyaa).await.is_empty());

        State::default().write(dir.path()).unwrap();
        assert_eq!(update_installed(dir.path(), &nyaa).await, ["nyaa"]);
    }

    #[tokio::test]
    async fn a_wrong_hash_keeps_the_installed_version() {
        let server = MockServer::start().await;
        let dir = tempfile::tempdir().unwrap();
        let list = entries(&server, entry(&server, "demo", "1.0.0")).await;
        install(dir.path(), &list[0]).await.unwrap();

        let mut bad = entry(&server, "demo", "2.0.0");
        bad.sha256 = "00".repeat(32);
        let list = entries(&server, bad).await;

        assert!(install(dir.path(), &list[0]).await.is_err());
        assert_eq!(
            installed_version(&dir.path().join("demo")),
            Some(Version::new(1, 0, 0))
        );
    }

    #[tokio::test]
    async fn an_id_cannot_escape_the_extension_folder() {
        let server = MockServer::start().await;
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("extensions");
        let list = entries(&server, entry(&server, "../escape", "1.0.0")).await;

        assert!(install(&root, &list[0]).await.is_err());
        assert!(!dir.path().join("escape").exists());
    }

    #[tokio::test]
    async fn plain_http_is_refused_outside_tests() {
        let server = MockServer::start().await;
        let url = publish(&server, vec![]).await;
        let strict = client(true).unwrap();
        assert!(fetch(&strict, &url, MAX_INDEX).await.is_err());
    }
}
