//! Update checks and verified downloads.
//!
//! The release pipeline publishes installers on GitHub Releases. This module
//! asks the GitHub API for the newest published release, compares it with the
//! version compiled into this binary, and (when the caller asks) downloads the
//! matching artifact and verifies its SHA-256 against the release's
//! `SHA256SUMS` asset.
//!
//! It deliberately knows nothing about Qt or process replacement. Installing
//! an AppImage or running a Windows installer belongs to the frontend, which
//! owns the executable and the Qt event loop.
//!
//! # Testing without a release
//!
//! Set `KITSUNE_UPDATE_API_BASE` to a local server (see
//! `scripts/mock-update.mjs`), or use [`Updater::with_api_base`] in a test.
//! The API shape is the one GitHub returns from
//! `repos/<owner>/<repo>/releases/latest`.

pub mod state;

pub use state::{UpdateState, UpdateStateStore, CHECK_INTERVAL_SECS};

use std::path::{Path, PathBuf};
use std::time::Duration;

use anyhow::{anyhow, bail, Context, Result};
use reqwest::Client;
use semver::Version;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

/// The repository whose releases are checked.
pub const REPO: &str = "AyoubToueti/Kitsune";

/// Default GitHub API origin.
pub const DEFAULT_API_BASE: &str = "https://api.github.com";

/// The checksum manifest produced by the release workflow.
pub const CHECKSUMS_ASSET: &str = "SHA256SUMS";

/// User-Agent sent to GitHub. The API rejects requests without one.
const USER_AGENT: &str = concat!("Kitsune/", env!("CARGO_PKG_VERSION"));

/// Environment override used by the mock-update script and local testing.
pub const API_BASE_ENV: &str = "KITSUNE_UPDATE_API_BASE";

/// Overrides [`InstallKind::detect`], for UI testing from a dev build.
pub const INSTALL_KIND_ENV: &str = "KITSUNE_UPDATE_INSTALL_KIND";

/// How much of a release body is kept for the UI.
const MAX_NOTES_CHARS: usize = 20_000;

/// How long to wait for the TCP/TLS connection to be established.
const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);

/// Total deadline for the small GitHub API and checksum requests.
const API_TIMEOUT: Duration = Duration::from_secs(30);

/// How long a single read may stall before the connection is considered dead.
///
/// This is deliberately not a total deadline: a large installer on a slow but
/// healthy connection may take much longer than [`API_TIMEOUT`].
const READ_TIMEOUT: Duration = Duration::from_secs(30);

/// The compiled-in application version.
pub fn current_version() -> &'static str {
    env!("CARGO_PKG_VERSION")
}

/// Which artifact, if any, this installation can apply itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum InstallKind {
    /// A portable AppImage. Replaced atomically and relaunched.
    AppImage,
    /// The per-user NSIS installer on Windows.
    WindowsInstaller,
    /// A `.deb` or `.rpm` install under `/usr/lib/kitsune`. The package
    /// manager owns these files, so Kitsune only notifies.
    PackageManaged,
    /// A development build or an unrecognised layout. Notify only.
    Unknown,
}

impl InstallKind {
    /// Whether Kitsune can safely replace this installation itself.
    pub fn can_self_install(self) -> bool {
        matches!(self, Self::AppImage | Self::WindowsInstaller)
    }

    /// The JSON wire spelling, matching the `Serialize` derive.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::AppImage => "appImage",
            Self::WindowsInstaller => "windowsInstaller",
            Self::PackageManaged => "packageManaged",
            Self::Unknown => "unknown",
        }
    }

    /// Detect the installation kind for the current process.
    ///
    /// `KITSUNE_UPDATE_INSTALL_KIND` overrides the auto-detection, so the
    /// mock-update script can exercise the AppImage flow from a `cargo run`
    /// build. Values: `appimage`, `windows`, `package`, `unknown`.
    pub fn detect() -> Self {
        if let Ok(value) = std::env::var(INSTALL_KIND_ENV) {
            match value.trim().to_ascii_lowercase().as_str() {
                "appimage" => return Self::AppImage,
                "windows" | "windowsinstaller" => return Self::WindowsInstaller,
                "package" | "packagemanaged" => return Self::PackageManaged,
                "unknown" => return Self::Unknown,
                _ => {}
            }
        }
        let appimage = std::env::var_os("APPIMAGE").map(PathBuf::from);
        let exe = std::env::current_exe().ok();
        Self::detect_with(
            appimage.as_deref(),
            exe.as_deref(),
            cfg!(windows),
            cfg!(target_os = "linux"),
        )
    }

    /// Pure form of [`Self::detect`], so tests can exercise every layout.
    pub fn detect_with(
        appimage: Option<&Path>,
        exe: Option<&Path>,
        windows: bool,
        linux: bool,
    ) -> Self {
        if windows {
            return Self::WindowsInstaller;
        }
        if !linux {
            return Self::Unknown;
        }
        if appimage.is_some_and(|p| !p.as_os_str().is_empty()) {
            return Self::AppImage;
        }
        let under_system_install = exe
            .and_then(Path::parent)
            .and_then(Path::parent)
            .and_then(Path::file_name)
            .is_some_and(|dir| dir == "kitsune");
        if under_system_install {
            return Self::PackageManaged;
        }
        Self::Unknown
    }
}

/// One downloadable release asset.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateAsset {
    pub name: String,
    pub url: String,
    pub size: u64,
}

/// A newer release that the reader can install.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateInfo {
    pub current_version: String,
    pub version: String,
    pub tag: String,
    pub notes: String,
    pub page_url: String,
    pub published_at: Option<String>,
    pub install_kind: InstallKind,
    /// The artifact for this installation, or `None` when it must be
    /// downloaded by hand (`.deb`/`.rpm`/dev build).
    pub asset: Option<UpdateAsset>,
    /// URL of the release's checksum manifest, when present.
    #[serde(skip)]
    pub checksums_url: Option<String>,
}

/// The answer to a successful check.
#[allow(clippy::large_enum_variant)]
#[derive(Debug, Clone, PartialEq)]
pub enum CheckOutcome {
    /// This build is current.
    UpToDate { current: String },
    /// A newer release exists.
    Available(UpdateInfo),
}

/// Progress while downloading an update.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateProgress {
    pub downloaded: u64,
    pub total: u64,
    pub percent: u32,
    pub bytes_per_second: u64,
}

impl UpdateProgress {
    fn new(downloaded: u64, total: u64, bytes_per_second: u64) -> Self {
        let percent = downloaded
            .saturating_mul(100)
            .checked_div(total)
            .unwrap_or(0)
            .min(100) as u32;
        Self {
            downloaded,
            total,
            percent,
            bytes_per_second,
        }
    }
}

/// A downloaded, checksum-verified update ready to install.
#[derive(Debug, Clone, PartialEq)]
pub struct DownloadedUpdate {
    pub version: String,
    pub asset_name: String,
    pub install_kind: InstallKind,
    /// Location on disk. Not serialised to QML; the backend keeps it private.
    pub path: PathBuf,
}

/// GitHub's release JSON, reduced to the fields Kitsune uses.
#[derive(Debug, Deserialize)]
struct GitHubRelease {
    tag_name: String,
    html_url: String,
    #[serde(default)]
    body: Option<String>,
    #[serde(default)]
    published_at: Option<String>,
    #[serde(default)]
    assets: Vec<GitHubAsset>,
}

#[derive(Debug, Clone, Deserialize)]
struct GitHubAsset {
    name: String,
    browser_download_url: String,
    #[serde(default)]
    size: u64,
}

/// The network client used by update checks and downloads.
#[derive(Debug, Clone)]
pub struct Updater {
    client: Client,
    api_base: String,
    api_timeout: Duration,
}

impl Updater {
    /// Build the updater with the default GitHub API origin.
    ///
    /// `KITSUNE_UPDATE_API_BASE` overrides it, which is how the mock-update
    /// script makes the UI exercise a release without talking to GitHub.
    pub fn new() -> Result<Self> {
        let api_base = std::env::var(API_BASE_ENV)
            .ok()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| DEFAULT_API_BASE.to_string());
        Self::with_api_base(api_base)
    }

    /// Build the updater against a specific API origin, for tests.
    pub fn with_api_base(api_base: impl Into<String>) -> Result<Self> {
        Self::with_timeouts(api_base, API_TIMEOUT, READ_TIMEOUT)
    }

    /// Build with explicit timeouts, so tests can prove the download path is
    /// not capped by the API request deadline.
    fn with_timeouts(
        api_base: impl Into<String>,
        api_timeout: Duration,
        read_timeout: Duration,
    ) -> Result<Self> {
        let client = Client::builder()
            .user_agent(USER_AGENT)
            .connect_timeout(CONNECT_TIMEOUT)
            .read_timeout(read_timeout)
            .build()
            .context("could not build the update HTTP client")?;
        Ok(Self {
            client,
            api_base: api_base.into().trim_end_matches('/').to_string(),
            api_timeout,
        })
    }

    /// The API origin in use, for diagnostics.
    pub fn api_base(&self) -> &str {
        &self.api_base
    }

    /// Ask GitHub for the newest published release and compare it to
    /// `current`.
    pub async fn check(&self, current: &str) -> Result<CheckOutcome> {
        self.check_for(current, InstallKind::detect()).await
    }

    /// [`Self::check`] with an explicit installation kind, so tests do not
    /// depend on the layout of the machine running them.
    pub(crate) async fn check_for(&self, current: &str, kind: InstallKind) -> Result<CheckOutcome> {
        let url = format!("{}/repos/{REPO}/releases/latest", self.api_base);
        let response = self
            .client
            .get(&url)
            .header(reqwest::header::ACCEPT, "application/vnd.github+json")
            .header(reqwest::header::USER_AGENT, USER_AGENT)
            .timeout(self.api_timeout)
            .send()
            .await
            .with_context(|| format!("could not reach {url}"))?;

        let status = response.status();
        if !status.is_success() {
            let detail = response
                .text()
                .await
                .unwrap_or_default()
                .chars()
                .take(300)
                .collect::<String>();
            let hint = match status.as_u16() {
                403 | 429 => " (GitHub may be rate limiting; try again later)",
                _ => "",
            };
            bail!("update check failed: HTTP {status}{hint}: {detail}");
        }

        let release: GitHubRelease = response
            .json()
            .await
            .context("could not decode the GitHub release response")?;

        let current = normalize_version(current);
        let tag = release.tag_name.trim().to_string();
        let latest = normalize_version(&tag);

        let current_parsed = Version::parse(&current)
            .with_context(|| format!("this build's version {current:?} is not valid semver"))?;
        let latest_parsed = Version::parse(&latest)
            .with_context(|| format!("release tag {tag:?} is not valid semver"))?;

        if latest_parsed <= current_parsed {
            return Ok(CheckOutcome::UpToDate { current });
        }

        let assets = release
            .assets
            .iter()
            .map(|asset| UpdateAsset {
                name: asset.name.clone(),
                url: asset.browser_download_url.clone(),
                size: asset.size,
            })
            .collect::<Vec<_>>();
        let asset = select_asset(&assets, kind).cloned();
        let checksums_url = release
            .assets
            .iter()
            .find(|asset| asset.name.eq_ignore_ascii_case(CHECKSUMS_ASSET))
            .map(|asset| asset.browser_download_url.clone());

        let notes = release
            .body
            .unwrap_or_default()
            .chars()
            .take(MAX_NOTES_CHARS)
            .collect::<String>();

        Ok(CheckOutcome::Available(UpdateInfo {
            current_version: current,
            version: latest,
            tag,
            notes,
            page_url: release.html_url,
            published_at: release.published_at,
            install_kind: kind,
            asset,
            checksums_url,
        }))
    }

    /// Download `update` to a temp file and verify its SHA-256.
    ///
    /// Progress is reported as chunks arrive. The file is removed on any
    /// failure, so a partial download is never installable.
    pub async fn download<F>(
        &self,
        update: &UpdateInfo,
        mut on_progress: F,
    ) -> Result<DownloadedUpdate>
    where
        F: FnMut(UpdateProgress) + Send,
    {
        let asset = update
            .asset
            .as_ref()
            .ok_or_else(|| anyhow!("this installation has no downloadable update artifact"))?;

        let checksums_url = update.checksums_url.as_ref().ok_or_else(|| {
            anyhow!("the release has no {CHECKSUMS_ASSET}; refusing an unverified download")
        })?;
        let expected = self.expected_checksum(checksums_url, &asset.name).await?;

        let safe_name = Path::new(&asset.name)
            .file_name()
            .and_then(|name| name.to_str())
            .ok_or_else(|| anyhow!("release asset has an unusable name: {:?}", asset.name))?;
        let dir = std::env::temp_dir().join("kitsune-updates");
        tokio::fs::create_dir_all(&dir)
            .await
            .with_context(|| format!("could not create {}", dir.display()))?;
        let final_path = dir.join(safe_name);
        let part_path = dir.join(format!("{safe_name}.part"));
        let _ = tokio::fs::remove_file(&part_path).await;

        // No total deadline here: installers can be large, and a slow but
        // healthy connection may legitimately take longer than the API
        // timeout. The client's read timeout still catches stalled transfers.
        let started = std::time::Instant::now();
        let mut response = self
            .client
            .get(&asset.url)
            .header(reqwest::header::USER_AGENT, USER_AGENT)
            .send()
            .await
            .with_context(|| format!("could not download {}", asset.url))?;

        if !response.status().is_success() {
            bail!("download failed: HTTP {}", response.status());
        }

        let total = response.content_length().unwrap_or(asset.size);
        let mut file = tokio::fs::File::create(&part_path)
            .await
            .with_context(|| format!("could not create {}", part_path.display()))?;
        let mut hasher = Sha256::new();
        let mut downloaded = 0u64;

        on_progress(UpdateProgress::new(0, total, 0));

        let result = async {
            use tokio::io::AsyncWriteExt;

            while let Some(chunk) = response.chunk().await? {
                downloaded += chunk.len() as u64;
                hasher.update(&chunk);
                file.write_all(&chunk).await?;
                let elapsed = started.elapsed().as_secs_f64();
                let bytes_per_second = if elapsed > 0.0 {
                    (downloaded as f64 / elapsed) as u64
                } else {
                    0
                };
                on_progress(UpdateProgress::new(downloaded, total, bytes_per_second));
            }
            file.flush().await?;
            Ok::<(), anyhow::Error>(())
        }
        .await;

        if let Err(err) = result {
            // Drop before removing: Windows refuses to unlink an open file.
            drop(file);
            let _ = tokio::fs::remove_file(&part_path).await;
            return Err(err).with_context(|| format!("failed while downloading {}", asset.name));
        }
        drop(file);

        let actual = hex::encode(hasher.finalize());
        if actual != expected {
            let _ = tokio::fs::remove_file(&part_path).await;
            bail!(
                "checksum mismatch for {}: expected {expected}, got {actual}",
                asset.name
            );
        }

        // `rename` cannot replace an existing file on Windows, and a retry
        // should not depend on the old download being absent.
        let _ = tokio::fs::remove_file(&final_path).await;
        tokio::fs::rename(&part_path, &final_path)
            .await
            .with_context(|| {
                format!("could not move the download into {}", final_path.display())
            })?;

        Ok(DownloadedUpdate {
            version: update.version.clone(),
            asset_name: asset.name.clone(),
            install_kind: update.install_kind,
            path: final_path,
        })
    }

    async fn expected_checksum(&self, url: &str, asset_name: &str) -> Result<String> {
        let response = self
            .client
            .get(url)
            .header(reqwest::header::USER_AGENT, USER_AGENT)
            .timeout(self.api_timeout)
            .send()
            .await
            .with_context(|| format!("could not download {CHECKSUMS_ASSET}"))?;
        if !response.status().is_success() {
            bail!(
                "could not download {CHECKSUMS_ASSET}: HTTP {}",
                response.status()
            );
        }
        let manifest = response
            .text()
            .await
            .context("could not read the checksum manifest")?;
        checksum_for(&manifest, asset_name)
            .ok_or_else(|| anyhow!("{CHECKSUMS_ASSET} has no entry for {asset_name}"))
    }
}

/// Strip a leading `v` from a tag, so `v1.3.1` and `1.3.1` compare equal.
fn normalize_version(value: &str) -> String {
    value.trim().trim_start_matches('v').to_string()
}

/// Pick the artifact matching this installation, preferring x86_64 when a
/// release ever carries more than one.
pub fn select_asset(assets: &[UpdateAsset], kind: InstallKind) -> Option<&UpdateAsset> {
    let matches = |name: &str| match kind {
        InstallKind::AppImage => name.ends_with(".AppImage"),
        InstallKind::WindowsInstaller => {
            name.to_ascii_lowercase().ends_with(".exe")
                && name.to_ascii_lowercase().contains("setup")
        }
        InstallKind::PackageManaged | InstallKind::Unknown => false,
    };

    let candidates = assets.iter().filter(|asset| matches(&asset.name));
    candidates
        .clone()
        .find(|asset| asset.name.contains("x86_64"))
        .or_else(|| candidates.into_iter().next())
}

/// Parse one `sha256sum`-format manifest line for `asset_name`.
///
/// Handles both the plain `hash  name` form and the binary-mode `hash *name`
/// spelling. Comparison is case-insensitive on the hash, which is always
/// lowercase hex in a manifest but cheap to accept either way.
pub fn checksum_for(manifest: &str, asset_name: &str) -> Option<String> {
    manifest.lines().find_map(|line| {
        let mut parts = line.split_whitespace();
        let hash = parts.next()?;
        let name = parts.next()?.trim_start_matches('*');
        if name == asset_name && hash.len() == 64 && hash.chars().all(|c| c.is_ascii_hexdigit()) {
            Some(hash.to_ascii_lowercase())
        } else {
            None
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use wiremock::matchers::{method, path};
    use wiremock::{Mock, MockServer, ResponseTemplate};

    fn asset(name: &str, url: &str) -> UpdateAsset {
        UpdateAsset {
            name: name.into(),
            url: url.into(),
            size: 10,
        }
    }

    #[test]
    fn versions_compare_newer_equal_and_older() {
        let newer = Version::parse("1.4.0").unwrap();
        let current = Version::parse("1.3.1").unwrap();
        let older = Version::parse("1.2.9").unwrap();
        assert!(newer > current);
        assert!(older < current);
        assert_eq!(normalize_version("v1.3.1"), "1.3.1");
    }

    #[test]
    fn appimage_assets_are_selected_by_suffix() {
        let assets = vec![
            asset("Kitsune-1.4.0-x86_64.AppImage", "https://example.test/a"),
            asset("kitsune_1.4.0_amd64.deb", "https://example.test/b"),
        ];
        let picked = select_asset(&assets, InstallKind::AppImage).unwrap();
        assert_eq!(picked.name, "Kitsune-1.4.0-x86_64.AppImage");
    }

    #[test]
    fn windows_setup_exe_is_selected() {
        let assets = vec![
            asset("Kitsune_1.4.0_x64-setup.exe", "https://example.test/setup"),
            asset("Kitsune_1.4.0_x64.zip", "https://example.test/zip"),
        ];
        let picked = select_asset(&assets, InstallKind::WindowsInstaller).unwrap();
        assert_eq!(picked.name, "Kitsune_1.4.0_x64-setup.exe");
    }

    #[test]
    fn package_managed_installs_have_no_auto_asset() {
        let assets = vec![asset("kitsune_1.4.0_amd64.deb", "https://example.test/deb")];
        assert!(select_asset(&assets, InstallKind::PackageManaged).is_none());
    }

    #[test]
    fn install_kind_detection_distinguishes_appimage_and_system_install() {
        assert_eq!(
            InstallKind::detect_with(
                Some(Path::new("/home/u/Kitsune.AppImage")),
                None,
                false,
                true
            ),
            InstallKind::AppImage
        );
        assert_eq!(
            InstallKind::detect_with(
                None,
                Some(Path::new("/usr/lib/kitsune/bin/kitsune")),
                false,
                true
            ),
            InstallKind::PackageManaged
        );
        assert_eq!(
            InstallKind::detect_with(Some(Path::new("")), None, false, true),
            InstallKind::Unknown
        );
        assert_eq!(
            InstallKind::detect_with(None, None, true, false),
            InstallKind::WindowsInstaller
        );
    }

    #[test]
    fn checksums_parse_both_sha256sum_spellings() {
        let manifest = format!(
            "{}  Kitsune-1.4.0-x86_64.AppImage\n{} *other.exe\n",
            "a".repeat(64),
            "b".repeat(64)
        );
        assert_eq!(
            checksum_for(&manifest, "Kitsune-1.4.0-x86_64.AppImage"),
            Some("a".repeat(64))
        );
        assert_eq!(checksum_for(&manifest, "other.exe"), Some("b".repeat(64)));
    }

    #[test]
    fn a_missing_or_malformed_checksum_is_rejected() {
        let manifest = "not-a-hash  file.AppImage\n";
        assert_eq!(checksum_for(manifest, "file.AppImage"), None);
        assert_eq!(checksum_for(manifest, "other.AppImage"), None);
    }

    fn release_json(tag: &str, assets: serde_json::Value) -> serde_json::Value {
        json!({
            "tag_name": tag,
            "html_url": "https://github.test/release",
            "body": "Release notes",
            "published_at": "2026-12-11T00:00:00Z",
            "assets": assets,
        })
    }

    fn update_info(
        asset_name: &str,
        asset_url: String,
        checksums_url: Option<String>,
    ) -> UpdateInfo {
        UpdateInfo {
            current_version: "1.3.1".into(),
            version: "99.0.0".into(),
            tag: "v99.0.0".into(),
            notes: String::new(),
            page_url: "https://example.test".into(),
            published_at: None,
            install_kind: InstallKind::AppImage,
            asset: Some(asset(asset_name, &asset_url)),
            checksums_url,
        }
    }

    #[tokio::test]
    async fn a_newer_release_is_reported() {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path(format!("/repos/{REPO}/releases/latest")))
            .respond_with(ResponseTemplate::new(200).set_body_json(release_json(
                "v99.0.0",
                json!([
                    {
                        "name": "Kitsune-99.0.0-x86_64.AppImage",
                        "browser_download_url": "http://example.test/appimage",
                        "size": 123
                    },
                    {
                        "name": CHECKSUMS_ASSET,
                        "browser_download_url": "http://example.test/SHA256SUMS",
                        "size": 100
                    }
                ]),
            )))
            .mount(&server)
            .await;

        let updater = Updater::with_api_base(server.uri()).unwrap();
        match updater
            .check_for("1.3.1", InstallKind::AppImage)
            .await
            .unwrap()
        {
            CheckOutcome::Available(info) => {
                assert_eq!(info.current_version, "1.3.1");
                assert_eq!(info.version, "99.0.0");
                assert_eq!(info.tag, "v99.0.0");
                assert!(info.checksums_url.is_some());
                assert!(info.asset.is_some());
            }
            other => panic!("expected an update, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn release_notes_are_kept_for_the_details_view() {
        let server = MockServer::start().await;
        let body = "x".repeat(MAX_NOTES_CHARS + 64);
        Mock::given(method("GET"))
            .and(path(format!("/repos/{REPO}/releases/latest")))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({
                "tag_name": "v99.0.0",
                "html_url": "https://github.test/release",
                "body": body,
                "published_at": "2026-12-11T00:00:00Z",
                "assets": [],
            })))
            .mount(&server)
            .await;

        let updater = Updater::with_api_base(server.uri()).unwrap();
        match updater
            .check_for("1.3.1", InstallKind::AppImage)
            .await
            .unwrap()
        {
            CheckOutcome::Available(info) => {
                assert_eq!(info.notes.chars().count(), MAX_NOTES_CHARS);
            }
            other => panic!("expected an update, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn a_package_managed_release_keeps_notes_and_page_but_selects_no_asset() {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path(format!("/repos/{REPO}/releases/latest")))
            .respond_with(ResponseTemplate::new(200).set_body_json(release_json(
                "v99.0.0",
                json!([
                    {
                        "name": "kitsune_99.0.0_amd64.deb",
                        "browser_download_url": "http://example.test/deb",
                        "size": 123
                    },
                    {
                        "name": CHECKSUMS_ASSET,
                        "browser_download_url": "http://example.test/SHA256SUMS",
                        "size": 100
                    }
                ]),
            )))
            .mount(&server)
            .await;

        let updater = Updater::with_api_base(server.uri()).unwrap();
        match updater
            .check_for("1.3.1", InstallKind::PackageManaged)
            .await
            .unwrap()
        {
            CheckOutcome::Available(info) => {
                assert_eq!(info.install_kind, InstallKind::PackageManaged);
                assert_eq!(info.notes, "Release notes");
                assert_eq!(info.page_url, "https://github.test/release");
                assert!(info.asset.is_none());
                assert!(info.checksums_url.is_some());
            }
            other => panic!("expected an update, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn an_invalid_release_tag_is_rejected() {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path(format!("/repos/{REPO}/releases/latest")))
            .respond_with(
                ResponseTemplate::new(200).set_body_json(release_json("nightly", json!([]))),
            )
            .mount(&server)
            .await;

        let updater = Updater::with_api_base(server.uri()).unwrap();
        let err = updater
            .check_for("1.3.1", InstallKind::AppImage)
            .await
            .unwrap_err()
            .to_string();
        assert!(err.contains("not valid semver"), "{err}");
        assert!(err.contains("nightly"), "{err}");
    }

    #[tokio::test]
    async fn the_same_or_older_release_is_up_to_date() {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path(format!("/repos/{REPO}/releases/latest")))
            .respond_with(
                ResponseTemplate::new(200).set_body_json(release_json("v1.3.1", json!([]))),
            )
            .mount(&server)
            .await;

        let updater = Updater::with_api_base(server.uri()).unwrap();
        assert_eq!(
            updater.check("1.3.1").await.unwrap(),
            CheckOutcome::UpToDate {
                current: "1.3.1".into()
            }
        );
    }

    #[tokio::test]
    async fn an_http_error_is_reported() {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path(format!("/repos/{REPO}/releases/latest")))
            .respond_with(ResponseTemplate::new(403).set_body_string("rate limited"))
            .mount(&server)
            .await;

        let updater = Updater::with_api_base(server.uri()).unwrap();
        let err = updater.check("1.3.1").await.unwrap_err().to_string();
        assert!(err.contains("403"));
    }

    #[tokio::test]
    async fn a_download_is_verified_against_the_manifest() {
        let server = MockServer::start().await;
        let bytes = b"new appimage bytes";
        let hash = hex::encode(Sha256::digest(bytes));
        Mock::given(method("GET"))
            .and(path("/app.asset"))
            .respond_with(ResponseTemplate::new(200).set_body_bytes(bytes.to_vec()))
            .mount(&server)
            .await;
        Mock::given(method("GET"))
            .and(path("/SHA256SUMS"))
            .respond_with(
                ResponseTemplate::new(200)
                    .set_body_string(format!("{hash}  Kitsune-99.0.0-x86_64.AppImage\n")),
            )
            .mount(&server)
            .await;

        let update = UpdateInfo {
            current_version: "1.3.1".into(),
            version: "99.0.0".into(),
            tag: "v99.0.0".into(),
            notes: String::new(),
            page_url: "https://example.test".into(),
            published_at: None,
            install_kind: InstallKind::AppImage,
            asset: Some(asset(
                "Kitsune-99.0.0-x86_64.AppImage",
                &format!("{}/app.asset", server.uri()),
            )),
            checksums_url: Some(format!("{}/SHA256SUMS", server.uri())),
        };

        let mut seen = Vec::new();
        let updater = Updater::with_api_base(server.uri()).unwrap();
        let downloaded = updater
            .download(&update, |progress| seen.push(progress))
            .await
            .unwrap();
        assert_eq!(downloaded.version, "99.0.0");
        assert_eq!(std::fs::read(&downloaded.path).unwrap(), bytes);
        assert!(seen.iter().any(|p| p.percent == 100));
        let _ = std::fs::remove_file(&downloaded.path);
    }

    #[tokio::test]
    async fn a_slow_download_is_not_capped_by_the_api_timeout() {
        let server = MockServer::start().await;
        let name = "Kitsune-99.0.0-slow.AppImage";
        let bytes = b"slow but healthy update";
        let hash = hex::encode(Sha256::digest(bytes));

        Mock::given(method("GET"))
            .and(path("/app.asset"))
            .respond_with(
                ResponseTemplate::new(200)
                    .set_delay(std::time::Duration::from_millis(300))
                    .set_body_bytes(bytes.to_vec()),
            )
            .mount(&server)
            .await;
        Mock::given(method("GET"))
            .and(path("/SHA256SUMS"))
            .respond_with(ResponseTemplate::new(200).set_body_string(format!("{hash}  {name}\n")))
            .mount(&server)
            .await;

        let update = update_info(
            name,
            format!("{}/app.asset", server.uri()),
            Some(format!("{}/SHA256SUMS", server.uri())),
        );
        let updater = Updater::with_timeouts(
            server.uri(),
            std::time::Duration::from_millis(100),
            std::time::Duration::from_secs(5),
        )
        .unwrap();

        let mut last = None;
        let downloaded = updater
            .download(&update, |progress| last = Some(progress))
            .await
            .unwrap();
        assert_eq!(std::fs::read(&downloaded.path).unwrap(), bytes);
        let last = last.unwrap();
        assert_eq!(last.downloaded, bytes.len() as u64);
        assert!(last.bytes_per_second > 0, "{last:?}");
        let _ = std::fs::remove_file(&downloaded.path);
    }

    #[tokio::test]
    async fn a_bad_checksum_removes_the_download() {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/app.asset"))
            .respond_with(ResponseTemplate::new(200).set_body_bytes(b"bytes".to_vec()))
            .mount(&server)
            .await;
        Mock::given(method("GET"))
            .and(path("/SHA256SUMS"))
            .respond_with(ResponseTemplate::new(200).set_body_string(format!(
                "{}  Kitsune-99.0.0-aarch64.AppImage\n",
                "0".repeat(64)
            )))
            .mount(&server)
            .await;

        let update = UpdateInfo {
            current_version: "1.3.1".into(),
            version: "99.0.0".into(),
            tag: "v99.0.0".into(),
            notes: String::new(),
            page_url: "https://example.test".into(),
            published_at: None,
            install_kind: InstallKind::AppImage,
            asset: Some(asset(
                "Kitsune-99.0.0-aarch64.AppImage",
                &format!("{}/app.asset", server.uri()),
            )),
            checksums_url: Some(format!("{}/SHA256SUMS", server.uri())),
        };

        let updater = Updater::with_api_base(server.uri()).unwrap();
        let err = updater
            .download(&update, |_| {})
            .await
            .unwrap_err()
            .to_string();
        assert!(err.contains("checksum mismatch"));
        let part = std::env::temp_dir()
            .join("kitsune-updates")
            .join("Kitsune-99.0.0-aarch64.AppImage.part");
        assert!(!part.exists());
    }

    #[tokio::test]
    async fn a_download_without_a_checksum_manifest_is_refused() {
        let updater = Updater::with_api_base("http://127.0.0.1:9").unwrap();
        let update = update_info(
            "Kitsune-99.0.0-x86_64.AppImage",
            "http://127.0.0.1:9/app.asset".into(),
            None,
        );

        let err = updater
            .download(&update, |_| {})
            .await
            .unwrap_err()
            .to_string();
        assert!(err.contains("no SHA256SUMS"), "{err}");
    }

    #[tokio::test]
    async fn a_missing_checksum_entry_removes_the_partial_download() {
        let server = MockServer::start().await;
        let name = "Kitsune-99.0.0-noentry.AppImage";
        Mock::given(method("GET"))
            .and(path("/app.asset"))
            .respond_with(ResponseTemplate::new(200).set_body_bytes(b"bytes".to_vec()))
            .mount(&server)
            .await;
        Mock::given(method("GET"))
            .and(path("/SHA256SUMS"))
            .respond_with(
                ResponseTemplate::new(200)
                    .set_body_string(format!("{}  some-other.AppImage\n", "0".repeat(64))),
            )
            .mount(&server)
            .await;

        let update = update_info(
            name,
            format!("{}/app.asset", server.uri()),
            Some(format!("{}/SHA256SUMS", server.uri())),
        );

        let updater = Updater::with_api_base(server.uri()).unwrap();
        let err = updater
            .download(&update, |_| {})
            .await
            .unwrap_err()
            .to_string();
        assert!(err.contains("has no entry"), "{err}");
        let part = std::env::temp_dir()
            .join("kitsune-updates")
            .join(format!("{name}.part"));
        assert!(!part.exists());
    }
}
