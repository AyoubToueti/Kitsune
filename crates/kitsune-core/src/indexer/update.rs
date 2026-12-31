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

/// Install every extension in the index that is missing or newer.
///
/// Returns the ids that changed. One bad entry is logged and skipped; only a
/// failure to read the index itself is an error.
pub async fn update_extensions(index_url: &str, dir: &Path) -> Result<Vec<String>, String> {
    run(index_url, dir, true).await
}

async fn run(index_url: &str, dir: &Path, https_only: bool) -> Result<Vec<String>, String> {
    let client = reqwest::Client::builder()
        // Also applies to redirects, which GitHub's downloads rely on.
        .https_only(https_only)
        .timeout(Duration::from_secs(60))
        .build()
        .map_err(|e| e.to_string())?;

    let bytes = fetch(&client, index_url, MAX_INDEX).await?;
    let index: Index = serde_json::from_slice(&bytes).map_err(|e| format!("bad index: {e}"))?;

    let mut updated = Vec::new();
    for entry in &index.extensions {
        match install(&client, dir, entry).await {
            Ok(true) => updated.push(entry.manifest.id.clone()),
            Ok(false) => {}
            Err(error) => {
                tracing::warn!("extension {} not updated: {error}", entry.manifest.id);
            }
        }
    }
    Ok(updated)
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

async fn install(client: &reqwest::Client, dir: &Path, entry: &IndexEntry) -> Result<bool, String> {
    let manifest = &entry.manifest;
    // Before the id is used in a path.
    validate(manifest)?;
    let version = Version::parse(&manifest.version).map_err(|e| format!("version: {e}"))?;
    let target = dir.join(&manifest.id);
    if installed_version(&target).is_some_and(|installed| installed >= version) {
        return Ok(false);
    }

    let wasm = fetch(client, &entry.url, MAX_WASM).await?;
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

    #[tokio::test]
    async fn installs_then_only_moves_forward() {
        let server = MockServer::start().await;
        let dir = tempfile::tempdir().unwrap();

        for (version, changes) in [("1.0.0", 1), ("1.0.0", 0), ("1.10.0", 1), ("1.9.0", 0)] {
            let url = publish(&server, vec![entry(&server, "demo", version)]).await;
            let updated = run(&url, dir.path(), false).await.unwrap();
            assert_eq!(updated.len(), changes, "at {version}");
        }
        assert_eq!(
            installed_version(&dir.path().join("demo")),
            Some(Version::new(1, 10, 0))
        );
    }

    #[tokio::test]
    async fn a_wrong_hash_keeps_the_installed_version() {
        let server = MockServer::start().await;
        let dir = tempfile::tempdir().unwrap();
        let url = publish(&server, vec![entry(&server, "demo", "1.0.0")]).await;
        run(&url, dir.path(), false).await.unwrap();

        let mut bad = entry(&server, "demo", "2.0.0");
        bad.sha256 = "00".repeat(32);
        let url = publish(&server, vec![bad]).await;

        assert!(run(&url, dir.path(), false).await.unwrap().is_empty());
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
        let url = publish(&server, vec![entry(&server, "../escape", "1.0.0")]).await;

        assert!(run(&url, &root, false).await.unwrap().is_empty());
        assert!(!dir.path().join("escape").exists());
    }

    #[tokio::test]
    async fn plain_http_is_refused_outside_tests() {
        let server = MockServer::start().await;
        let dir = tempfile::tempdir().unwrap();
        let url = publish(&server, vec![]).await;
        assert!(update_extensions(&url, dir.path()).await.is_err());
    }
}
