//! Transparent anime title logos from AniZip, with MetaHub as a fallback.
//!
//! AniZip's free mapping endpoint is keyed by AniList id and returns TVDB
//! artwork plus external ids among its mapping payload:
//!
//! ```text
//! GET https://api.ani.zip/mappings?anilist_id=16498
//! ```
//!
//! The `Clearlogo` image is preferred. When AniZip has no ClearLogo, MetaHub's
//! title logo is checked as a backup:
//!
//! ```text
//! HEAD https://images.metahub.space/logo/medium/tt2560140/img.png
//! ```
//!
//! MetaHub is keyed by IMDb id. Older or newly announced works often have no
//! IMDb mapping in AniZip (Fool Night, for example), so when AniZip cannot
//! supply one the resolver asks AniList for the work's titles/year/IMDb link
//! and, if still needed, searches Stremio's keyless Cinemeta catalogue for the
//! matching IMDb id before verifying the MetaHub image.
//!
//! A work without either logo simply falls back to the plain text heading in
//! the UI. Results are cached on disk so opening the same title repeatedly
//! does not re-download the (sometimes large) mapping response. Negative
//! results are refreshed after [`NEGATIVE_CACHE_TTL_SECS`] so artwork added
//! later can eventually appear.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result};
use reqwest::Client;
use serde::{Deserialize, Serialize};

/// AniZip's free, keyless mappings endpoint.
pub const ANIZIP_ENDPOINT: &str = "https://api.ani.zip/mappings";

/// Base URL for MetaHub's title artwork (used when AniZip has no logo).
pub const METAHUB_IMAGES_BASE: &str = "https://images.metahub.space";

/// AniList's public GraphQL endpoint, used to fill in artwork lookup metadata.
pub const ANILIST_GRAPHQL_ENDPOINT: &str = "https://graphql.anilist.co";

/// Stremio's keyless Cinemeta catalogue, used to map a title to an IMDb id.
pub const CINEMETA_BASE_URL: &str = "https://v3-cinemeta.strem.io";

/// Version of the logo fallback pipeline. Negative cache entries written by an
/// older pipeline are retried once so newly added lookup stages can run.
const FALLBACK_CACHE_VERSION: u32 = 1;

/// How long a successful "no logo" answer is trusted before asking again.
///
/// A positive result stays cached; a work that had no ClearLogo when first
/// opened gets another chance a week later.
pub const NEGATIVE_CACHE_TTL_SECS: u64 = 7 * 24 * 60 * 60;

/// How long one AniZip request may take before giving up.
const REQUEST_TIMEOUT: Duration = Duration::from_secs(15);

/// Sent so AniZip can identify the client, matching the updater and speed test.
const USER_AGENT: &str = concat!("Kitsune/", env!("CARGO_PKG_VERSION"));

/// Why a ClearLogo lookup failed.
///
/// A missing logo is NOT an error: it is `Ok(None)`. Only a request that could
/// not be completed or decoded lands here, and such failures are deliberately
/// not cached.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ClearLogoError {
    /// The request never completed (DNS, connect, timeout).
    Transport(String),
    /// The server answered with a non-success status other than 404.
    Status { status: u16, body: String },
    /// The response was not the JSON shape we expect.
    Decode(String),
}

impl std::fmt::Display for ClearLogoError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Transport(msg) => write!(f, "ClearLogo request failed: {msg}"),
            Self::Status { status, body } => {
                write!(f, "ClearLogo server returned HTTP {status}: {body}")
            }
            Self::Decode(msg) => write!(f, "could not decode ClearLogo response: {msg}"),
        }
    }
}

impl std::error::Error for ClearLogoError {}

/// The slice of AniZip's response needed here.
///
/// `images` can be missing or null for works TVDB has no artwork for, so it is
/// optional rather than a required array.
#[derive(Deserialize, Default)]
struct AniZipResponse {
    #[serde(default)]
    images: Option<Vec<AniZipImage>>,
    #[serde(default)]
    mappings: Option<AniZipMappings>,
}

#[derive(Deserialize, Default)]
struct AniZipMappings {
    #[serde(default)]
    imdb_id: Option<String>,
}

#[derive(Deserialize, Default)]
struct AniZipImage {
    #[serde(rename = "coverType", default)]
    cover_type: Option<String>,
    #[serde(default)]
    url: Option<String>,
}

/// What one AniZip mapping response tells us for logo resolution.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct AniZipArtwork {
    /// A TVDB ClearLogo URL, when AniZip has one.
    pub logo: Option<String>,
    /// The normalized IMDb id (`tt...`), when AniZip maps the work to one.
    pub imdb_id: Option<String>,
}

/// Normalize and validate an IMDb id so it is safe to put in a URL path.
fn normalize_imdb_id(raw: &str) -> Option<String> {
    let trimmed = raw.trim().to_ascii_lowercase();
    let digits = trimmed.strip_prefix("tt")?;
    if digits.is_empty() || !digits.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    Some(trimmed)
}

/// Pull an IMDb id out of an IMDb title URL such as
/// `https://www.imdb.com/title/tt43613803/`.
fn imdb_id_from_url(raw: &str) -> Option<String> {
    let lower = raw.trim().to_ascii_lowercase();
    let rest = lower.split("/title/").nth(1)?;
    let id: String = rest
        .chars()
        .take_while(|ch| ch.is_ascii_alphanumeric())
        .collect();
    normalize_imdb_id(&id)
}

/// Parse the ClearLogo URL and IMDb mapping out of an AniZip response body.
///
/// The comparison is case-insensitive because TVDB/AniZip spellings have
/// varied, and blank or non-HTTP URLs are ignored so QML never receives a
/// source it cannot load.
fn parse_artwork(body: &str) -> Result<AniZipArtwork, ClearLogoError> {
    let response: AniZipResponse =
        serde_json::from_str(body).map_err(|err| ClearLogoError::Decode(err.to_string()))?;

    let logo = response
        .images
        .unwrap_or_default()
        .into_iter()
        .find_map(|image| {
            let is_logo = image
                .cover_type
                .as_deref()
                .is_some_and(|kind| kind.eq_ignore_ascii_case("Clearlogo"));
            if !is_logo {
                return None;
            }

            image
                .url
                .map(|url| url.trim().to_string())
                .filter(|url| url.starts_with("https://") || url.starts_with("http://"))
        });

    let imdb_id = response
        .mappings
        .and_then(|mappings| mappings.imdb_id)
        .and_then(|raw| normalize_imdb_id(&raw));

    Ok(AniZipArtwork { logo, imdb_id })
}

/// A small HTTP client for AniZip.
pub struct AniZipClient {
    http: Client,
    endpoint: String,
}

impl AniZipClient {
    /// Build a client against the real AniZip endpoint.
    pub fn new() -> Self {
        Self::with_endpoint(ANIZIP_ENDPOINT)
    }

    /// Build a client against an arbitrary endpoint, for tests.
    pub fn with_endpoint(endpoint: impl Into<String>) -> Self {
        let http = Client::builder()
            .timeout(REQUEST_TIMEOUT)
            .user_agent(USER_AGENT)
            .build()
            .unwrap_or_else(|_| Client::new());
        Self {
            http,
            endpoint: endpoint.into(),
        }
    }

    /// Fetch the artwork/mapping fields for an AniList id.
    ///
    /// 404 means AniZip has no mapping for the id, which is treated as "no
    /// logo" rather than an error. Every other non-success status is an error
    /// so the caller does not cache a transient failure.
    pub async fn fetch(&self, anilist_id: i64) -> Result<AniZipArtwork, ClearLogoError> {
        let url = format!("{}?anilist_id={anilist_id}", self.endpoint);

        let response = self
            .http
            .get(&url)
            .header(reqwest::header::ACCEPT, "application/json")
            .send()
            .await
            .map_err(|err| ClearLogoError::Transport(err.to_string()))?;

        let status = response.status();
        if status.as_u16() == 404 {
            return Ok(AniZipArtwork::default());
        }

        let text = response
            .text()
            .await
            .map_err(|err| ClearLogoError::Transport(err.to_string()))?;

        if !status.is_success() {
            return Err(ClearLogoError::Status {
                status: status.as_u16(),
                body: text.chars().take(200).collect(),
            });
        }

        parse_artwork(&text)
    }
}

impl Default for AniZipClient {
    fn default() -> Self {
        Self::new()
    }
}

/// A tiny verifier for MetaHub's deterministic title-logo URLs.
pub struct MetaHubClient {
    http: Client,
    base_url: String,
}

impl MetaHubClient {
    /// Build a client against the real MetaHub image host.
    pub fn new() -> Self {
        Self::with_base_url(METAHUB_IMAGES_BASE)
    }

    /// Build a client against an arbitrary base URL, for tests.
    pub fn with_base_url(base_url: impl Into<String>) -> Self {
        let http = Client::builder()
            .timeout(REQUEST_TIMEOUT)
            .user_agent(USER_AGENT)
            .build()
            .unwrap_or_else(|_| Client::new());
        Self {
            http,
            base_url: base_url.into().trim_end_matches('/').to_string(),
        }
    }

    /// MetaHub's logo URL for a normalized IMDb id.
    fn logo_url(&self, imdb_id: &str) -> Option<String> {
        let id = normalize_imdb_id(imdb_id)?;
        Some(format!("{}/logo/medium/{id}/img.png", self.base_url))
    }

    /// Return MetaHub's logo URL if the image actually exists.
    ///
    /// MetaHub URLs are deterministic, so a HEAD check avoids handing QML a
    /// broken image or caching a permanent "positive" URL for a title with no
    /// artwork. 404 is a successful "no logo"; other failures are transient
    /// errors and are not cached.
    pub async fn verify_logo(&self, imdb_id: &str) -> Result<Option<String>, ClearLogoError> {
        let Some(url) = self.logo_url(imdb_id) else {
            return Ok(None);
        };

        let response = self
            .http
            .head(&url)
            .header(reqwest::header::ACCEPT, "image/*")
            .send()
            .await
            .map_err(|err| ClearLogoError::Transport(err.to_string()))?;

        let status = response.status();
        if status.as_u16() == 404 {
            return Ok(None);
        }
        if !status.is_success() {
            return Err(ClearLogoError::Status {
                status: status.as_u16(),
                body: String::new(),
            });
        }

        let content_type = response
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|value| value.to_str().ok())
            .map(|value| value.to_ascii_lowercase());
        let is_image = content_type
            .as_deref()
            .is_some_and(|value| value.starts_with("image/"));
        if !is_image {
            return Err(ClearLogoError::Decode(
                "MetaHub response was not an image".to_string(),
            ));
        }

        Ok(Some(url))
    }
}

impl Default for MetaHubClient {
    fn default() -> Self {
        Self::new()
    }
}

/// Title-level metadata used to find a work's IMDb id when AniZip has none.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct AniListTitleInfo {
    pub titles: Vec<String>,
    pub year: Option<u32>,
    pub format: Option<String>,
    pub imdb_id: Option<String>,
}

#[derive(Deserialize, Default)]
struct AniListEnvelope {
    #[serde(default)]
    data: Option<AniListData>,
    #[serde(default)]
    errors: Option<Vec<AniListGraphQLError>>,
}

#[derive(Deserialize, Default)]
struct AniListGraphQLError {
    #[serde(default)]
    message: Option<String>,
}

#[derive(Deserialize, Default)]
struct AniListData {
    #[serde(rename = "Media", default)]
    media: Option<AniListMedia>,
}

#[derive(Deserialize, Default)]
struct AniListMedia {
    #[serde(default)]
    title: Option<AniListTitles>,
    #[serde(rename = "startDate", default)]
    start_date: Option<AniListFuzzyDate>,
    #[serde(rename = "seasonYear", default)]
    season_year: Option<u32>,
    #[serde(default)]
    format: Option<String>,
    #[serde(rename = "externalLinks", default)]
    external_links: Option<Vec<AniListExternalLink>>,
}

#[derive(Deserialize, Default)]
struct AniListTitles {
    #[serde(default)]
    romaji: Option<String>,
    #[serde(default)]
    english: Option<String>,
    #[serde(default)]
    native: Option<String>,
    #[serde(rename = "userPreferred", default)]
    user_preferred: Option<String>,
}

#[derive(Deserialize, Default)]
struct AniListFuzzyDate {
    #[serde(default)]
    year: Option<u32>,
}

#[derive(Deserialize, Default)]
struct AniListExternalLink {
    #[serde(default)]
    site: Option<String>,
    #[serde(default)]
    url: Option<String>,
}

const ANILIST_TITLE_QUERY: &str = r#"
query ($id: Int) {
  Media(id: $id, type: ANIME) {
    title { romaji english native userPreferred }
    startDate { year }
    seasonYear
    format
    externalLinks { site url }
  }
}
"#;

/// A tiny AniList metadata reader for resolving fallback artwork ids.
pub struct AniListLookupClient {
    http: Client,
    endpoint: String,
}

impl AniListLookupClient {
    /// Build a client against the real AniList endpoint.
    pub fn new() -> Self {
        Self::with_endpoint(ANILIST_GRAPHQL_ENDPOINT)
    }

    /// Build a client against an arbitrary endpoint, for tests.
    pub fn with_endpoint(endpoint: impl Into<String>) -> Self {
        let http = Client::builder()
            .timeout(REQUEST_TIMEOUT)
            .user_agent(USER_AGENT)
            .build()
            .unwrap_or_else(|_| Client::new());
        Self {
            http,
            endpoint: endpoint.into(),
        }
    }

    /// Fetch the titles, year, format and any direct IMDb link for a work.
    ///
    /// `Ok(None)` means AniList has no metadata for the id. Non-success
    /// responses, transport errors and GraphQL errors are returned as errors
    /// so the caller does not cache a transient failure.
    pub async fn fetch(&self, anilist_id: i64) -> Result<Option<AniListTitleInfo>, ClearLogoError> {
        let body = serde_json::json!({
            "query": ANILIST_TITLE_QUERY,
            "variables": { "id": anilist_id },
        });
        let response = self
            .http
            .post(&self.endpoint)
            .header(reqwest::header::ACCEPT, "application/json")
            .json(&body)
            .send()
            .await
            .map_err(|err| ClearLogoError::Transport(err.to_string()))?;

        let status = response.status();
        let text = response
            .text()
            .await
            .map_err(|err| ClearLogoError::Transport(err.to_string()))?;
        if !status.is_success() {
            return Err(ClearLogoError::Status {
                status: status.as_u16(),
                body: text.chars().take(200).collect(),
            });
        }

        let envelope: AniListEnvelope =
            serde_json::from_str(&text).map_err(|err| ClearLogoError::Decode(err.to_string()))?;
        if let Some(errors) = envelope.errors.filter(|errors| !errors.is_empty()) {
            let message = errors
                .into_iter()
                .filter_map(|error| error.message)
                .collect::<Vec<_>>()
                .join("; ");
            return Err(ClearLogoError::Decode(format!(
                "AniList returned errors: {message}"
            )));
        }

        let Some(media) = envelope.data.and_then(|data| data.media) else {
            return Ok(None);
        };

        let mut titles = Vec::new();
        if let Some(title) = media.title {
            for candidate in [
                title.user_preferred,
                title.english,
                title.romaji,
                title.native,
            ]
            .into_iter()
            .flatten()
            {
                let trimmed = candidate.trim();
                if !trimmed.is_empty()
                    && !titles
                        .iter()
                        .any(|existing: &String| existing.eq_ignore_ascii_case(trimmed))
                {
                    titles.push(trimmed.to_string());
                }
            }
        }

        let year = media
            .start_date
            .and_then(|date| date.year)
            .or(media.season_year);
        let imdb_id = media
            .external_links
            .unwrap_or_default()
            .into_iter()
            .find_map(|link| {
                let url = link.url?;
                let is_imdb = link
                    .site
                    .as_deref()
                    .is_some_and(|site| site.eq_ignore_ascii_case("imdb"))
                    || url.to_ascii_lowercase().contains("imdb.com");
                if !is_imdb {
                    return None;
                }
                imdb_id_from_url(&url)
            });

        Ok(Some(AniListTitleInfo {
            titles,
            year,
            format: media.format,
            imdb_id,
        }))
    }
}

impl Default for AniListLookupClient {
    fn default() -> Self {
        Self::new()
    }
}

#[derive(Deserialize, Default)]
struct CinemetaResponse {
    #[serde(default)]
    metas: Vec<CinemetaMeta>,
}

#[derive(Deserialize, Default)]
struct CinemetaMeta {
    #[serde(default)]
    id: Option<String>,
    #[serde(default)]
    name: Option<String>,
    #[serde(rename = "releaseInfo", default)]
    release_info: Option<String>,
}

fn encode_path_component(input: &str) -> String {
    let mut encoded = String::with_capacity(input.len() * 3);
    for byte in input.as_bytes() {
        let byte = *byte;
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~') {
            encoded.push(byte as char);
        } else {
            encoded.push_str(&format!("%{byte:02X}"));
        }
    }
    encoded
}

fn normalize_title_key(value: &str) -> String {
    value
        .chars()
        .flat_map(char::to_lowercase)
        .filter(|ch| ch.is_alphanumeric())
        .collect()
}

fn leading_year(value: &str) -> Option<u32> {
    let prefix: String = value
        .trim()
        .chars()
        .take_while(|ch| ch.is_ascii_digit())
        .take(4)
        .collect();
    if prefix.len() == 4 {
        prefix.parse().ok()
    } else {
        None
    }
}

/// Pick the best IMDb id from a Cinemeta search result.
///
/// Requires an exact punctuation/spacing-insensitive title match. A year match
/// is strongly preferred; a one-year drift is tolerated because anime
/// premieres can be dated differently between databases. With no matching
/// title (or a clearly different year) this returns `None` rather than risk
/// showing another work's logo.
fn pick_cinemeta_match(
    metas: &[CinemetaMeta],
    titles: &[String],
    year: Option<u32>,
) -> Option<String> {
    let wanted: Vec<String> = titles
        .iter()
        .map(|title| normalize_title_key(title))
        .filter(|title| !title.is_empty())
        .collect();
    if wanted.is_empty() {
        return None;
    }

    let mut best: Option<(u8, String)> = None;
    for meta in metas {
        let Some(id) = meta.id.as_deref().and_then(normalize_imdb_id) else {
            continue;
        };
        let Some(name) = meta.name.as_deref().map(normalize_title_key) else {
            continue;
        };
        if !wanted.iter().any(|title| *title == name) {
            continue;
        }

        let meta_year = meta.release_info.as_deref().and_then(leading_year);
        let score = match (year, meta_year) {
            (Some(wanted_year), Some(found_year)) if wanted_year == found_year => 0,
            (Some(wanted_year), Some(found_year)) if wanted_year.abs_diff(found_year) <= 1 => 1,
            (Some(_), Some(_)) => continue,
            _ => 2,
        };
        if score == 0 {
            return Some(id);
        }
        if best
            .as_ref()
            .map_or(true, |(best_score, _)| score < *best_score)
        {
            best = Some((score, id));
        }
    }
    best.map(|(_, id)| id)
}

/// Finds a work's IMDb id through Stremio's keyless Cinemeta catalogue.
pub struct CinemetaClient {
    http: Client,
    base_url: String,
}

impl CinemetaClient {
    /// Build a client against the real Cinemeta catalogue.
    pub fn new() -> Self {
        Self::with_base_url(CINEMETA_BASE_URL)
    }

    /// Build a client against an arbitrary base URL, for tests.
    pub fn with_base_url(base_url: impl Into<String>) -> Self {
        let http = Client::builder()
            .timeout(REQUEST_TIMEOUT)
            .user_agent(USER_AGENT)
            .build()
            .unwrap_or_else(|_| Client::new());
        Self {
            http,
            base_url: base_url.into().trim_end_matches('/').to_string(),
        }
    }

    async fn search(&self, kind: &str, title: &str) -> Result<Vec<CinemetaMeta>, ClearLogoError> {
        let url = format!(
            "{}/catalog/{kind}/top/search={}.json",
            self.base_url,
            encode_path_component(title)
        );
        let response = self
            .http
            .get(&url)
            .header(reqwest::header::ACCEPT, "application/json")
            .send()
            .await
            .map_err(|err| ClearLogoError::Transport(err.to_string()))?;

        let status = response.status();
        if status.as_u16() == 404 {
            return Ok(Vec::new());
        }
        let text = response
            .text()
            .await
            .map_err(|err| ClearLogoError::Transport(err.to_string()))?;
        if !status.is_success() {
            return Err(ClearLogoError::Status {
                status: status.as_u16(),
                body: text.chars().take(200).collect(),
            });
        }

        let parsed: CinemetaResponse =
            serde_json::from_str(&text).map_err(|err| ClearLogoError::Decode(err.to_string()))?;
        Ok(parsed.metas)
    }

    /// Search Cinemeta for one of `titles` and return the matching IMDb id.
    pub async fn find_imdb_id(
        &self,
        titles: &[String],
        year: Option<u32>,
        format: Option<&str>,
    ) -> Result<Option<String>, ClearLogoError> {
        if titles.is_empty() {
            return Ok(None);
        }
        let kinds: [&str; 2] = if format.is_some_and(|kind| kind.eq_ignore_ascii_case("MOVIE")) {
            ["movie", "series"]
        } else {
            ["series", "movie"]
        };

        for kind in kinds {
            for title in titles {
                let metas = self.search(kind, title).await?;
                if let Some(id) = pick_cinemeta_match(&metas, titles, year) {
                    return Ok(Some(id));
                }
            }
        }
        Ok(None)
    }
}

impl Default for CinemetaClient {
    fn default() -> Self {
        Self::new()
    }
}

/// One cached resolution. `url: None` is a known "no logo" result, kept with
/// the time it was fetched so it can expire and be retried later.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CacheEntry {
    url: Option<String>,
    fetched_at: u64,
    /// Version of the fallback pipeline that produced this entry. Older
    /// negative entries default to 0 and are retried once instead of
    /// suppressing a newly added fallback for a whole week.
    #[serde(default)]
    fallback_version: u32,
}

type CacheMap = BTreeMap<i64, CacheEntry>;

/// The disk-backed map of AniList id to resolved logo URL.
pub struct ClearLogoCache {
    path: PathBuf,
    entries: Mutex<CacheMap>,
}

impl ClearLogoCache {
    /// The cache at the default location for this platform.
    pub fn new() -> Self {
        Self::at(default_cache_path())
    }

    /// The cache at an explicit path, for tests.
    pub fn at(path: impl Into<PathBuf>) -> Self {
        let path = path.into();
        let entries = std::fs::read_to_string(&path)
            .ok()
            .and_then(|text| serde_json::from_str(&text).ok())
            .unwrap_or_default();
        Self {
            path,
            entries: Mutex::new(entries),
        }
    }

    /// Path the cache reads and writes, for tests and diagnostics.
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// A fresh cached value, if there is one.
    ///
    /// `Some(Some(url))` is a positive hit, `Some(None)` is a negative hit that
    /// has not expired, and `None` means a lookup is needed.
    fn get_fresh(&self, anilist_id: i64, now: u64) -> Option<Option<String>> {
        let entries = self.entries.lock().expect("clear logo cache poisoned");
        let entry = entries.get(&anilist_id)?;
        match &entry.url {
            Some(url) => Some(Some(url.clone())),
            None if entry.fallback_version >= FALLBACK_CACHE_VERSION
                && !negative_is_stale(entry.fetched_at, now) =>
            {
                Some(None)
            }
            None => None,
        }
    }

    /// Remember a resolved answer and persist the whole map atomically.
    ///
    /// A write failure is logged but does not fail the caller: the URL is
    /// still valid for this run, and the cache can be written on a later
    /// resolution.
    fn store(&self, anilist_id: i64, url: Option<String>, now: u64) {
        let mut entries = self.entries.lock().expect("clear logo cache poisoned");
        entries.insert(
            anilist_id,
            CacheEntry {
                url,
                fetched_at: now,
                fallback_version: FALLBACK_CACHE_VERSION,
            },
        );

        let json = match serde_json::to_string_pretty(&*entries) {
            Ok(json) => json,
            Err(err) => {
                tracing::warn!("could not encode clear logo cache: {err:#}");
                return;
            }
        };

        if let Err(err) = write_atomic(&self.path, &json) {
            tracing::warn!(
                "could not write clear logo cache {}: {err:#}",
                self.path.display()
            );
        }
    }
}

impl Default for ClearLogoCache {
    fn default() -> Self {
        Self::new()
    }
}

/// Where the ClearLogo cache lives, matching the other JSON stores under the
/// app's data directory.
pub fn default_cache_path() -> PathBuf {
    dirs::data_dir()
        .unwrap_or_else(std::env::temp_dir)
        .join("kitsune")
        .join("logos_cache.json")
}

/// Whether a cached negative answer is old enough to ask AniZip again.
///
/// A timestamp in the future is treated as stale so a clock change cannot hide
/// a logo forever.
fn negative_is_stale(fetched_at: u64, now: u64) -> bool {
    fetched_at == 0 || now < fetched_at || now - fetched_at >= NEGATIVE_CACHE_TTL_SECS
}

fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn write_atomic(path: &Path, contents: &str) -> Result<()> {
    let dir = path
        .parent()
        .context("clear logo cache path has no parent directory")?;
    std::fs::create_dir_all(dir).with_context(|| format!("failed to create {}", dir.display()))?;

    let temp = path.with_extension("json.tmp");
    std::fs::write(&temp, contents)
        .with_context(|| format!("failed to write {}", temp.display()))?;
    std::fs::rename(&temp, path)
        .with_context(|| format!("failed to rename {} to {}", temp.display(), path.display()))?;
    Ok(())
}

/// Resolves ClearLogos with a persistent cache in front of AniZip and MetaHub.
pub struct ClearLogoService {
    client: AniZipClient,
    metahub: MetaHubClient,
    anilist: AniListLookupClient,
    cinemeta: CinemetaClient,
    cache: ClearLogoCache,
}

impl ClearLogoService {
    /// The service at the default endpoints and cache location.
    pub fn new() -> Self {
        Self {
            client: AniZipClient::new(),
            metahub: MetaHubClient::new(),
            anilist: AniListLookupClient::new(),
            cinemeta: CinemetaClient::new(),
            cache: ClearLogoCache::new(),
        }
    }

    /// A service with an explicit AniZip client and cache path, for tests.
    pub fn with_client_and_cache(client: AniZipClient, cache_path: impl Into<PathBuf>) -> Self {
        Self::with_all_clients_and_cache(
            client,
            MetaHubClient::new(),
            AniListLookupClient::new(),
            CinemetaClient::new(),
            cache_path,
        )
    }

    /// A service with explicit AniZip/MetaHub clients and cache path.
    pub fn with_clients_and_cache(
        client: AniZipClient,
        metahub: MetaHubClient,
        cache_path: impl Into<PathBuf>,
    ) -> Self {
        Self::with_all_clients_and_cache(
            client,
            metahub,
            AniListLookupClient::new(),
            CinemetaClient::new(),
            cache_path,
        )
    }

    /// A service with every artwork client and cache path explicit, for tests.
    pub fn with_all_clients_and_cache(
        client: AniZipClient,
        metahub: MetaHubClient,
        anilist: AniListLookupClient,
        cinemeta: CinemetaClient,
        cache_path: impl Into<PathBuf>,
    ) -> Self {
        Self {
            client,
            metahub,
            anilist,
            cinemeta,
            cache: ClearLogoCache::at(cache_path),
        }
    }

    /// Resolve the ClearLogo for an AniList id.
    ///
    /// Fresh cached entries answer without a request; transient failures are
    /// returned as errors and are not stored. AniZip's ClearLogo wins when
    /// present. Otherwise MetaHub's logo is checked as a fallback: first with
    /// AniZip's IMDb mapping, then via AniList's titles/links and Cinemeta when
    /// AniZip has no IMDb id. A successful lookup with no logo from either
    /// source is cached as a negative entry and refreshed after
    /// [`NEGATIVE_CACHE_TTL_SECS`].
    pub async fn resolve(&self, anilist_id: i64) -> Result<Option<String>, ClearLogoError> {
        if anilist_id <= 0 {
            return Ok(None);
        }

        let now = unix_now();
        if let Some(hit) = self.cache.get_fresh(anilist_id, now) {
            return Ok(hit);
        }

        let artwork = self.client.fetch(anilist_id).await?;
        let logo = match artwork.logo {
            Some(url) => Some(url),
            None => {
                let imdb_id = match artwork.imdb_id {
                    Some(id) => Some(id),
                    None => match self.anilist.fetch(anilist_id).await? {
                        Some(meta) => match meta.imdb_id {
                            Some(id) => Some(id),
                            None => {
                                self.cinemeta
                                    .find_imdb_id(&meta.titles, meta.year, meta.format.as_deref())
                                    .await?
                            }
                        },
                        None => None,
                    },
                };
                match imdb_id.as_deref() {
                    Some(imdb_id) => self.metahub.verify_logo(imdb_id).await?,
                    None => None,
                }
            }
        };
        self.cache.store(anilist_id, logo.clone(), unix_now());
        Ok(logo)
    }

    /// Path of the persistent cache, for diagnostics/tests.
    pub fn cache_path(&self) -> &Path {
        self.cache.path()
    }
}

impl Default for ClearLogoService {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use wiremock::matchers::{method, path, query_param};
    use wiremock::{Mock, MockServer, ResponseTemplate};

    const LOGO_URL: &str = "https://artworks.thetvdb.com/banners/series/267440/icons/logo.jpg";

    fn response_with_images(images: serde_json::Value) -> String {
        serde_json::json!({ "images": images }).to_string()
    }

    #[test]
    fn picks_the_clearlogo_ignoring_case() {
        let body = response_with_images(serde_json::json!([
            { "coverType": "Banner", "url": "https://example.test/banner.jpg" },
            { "coverType": "clearlogo", "url": LOGO_URL }
        ]));

        assert_eq!(
            parse_artwork(&body).unwrap().logo.as_deref(),
            Some(LOGO_URL)
        );
    }

    #[test]
    fn no_images_or_no_logo_is_a_successful_none() {
        for body in [
            "{}".to_string(),
            r#"{"images":null}"#.to_string(),
            r#"{"images":[]}"#.to_string(),
            response_with_images(serde_json::json!([
                { "coverType": "Poster", "url": "https://example.test/poster.jpg" }
            ])),
        ] {
            assert_eq!(parse_artwork(&body).unwrap().logo, None, "{body}");
        }
    }

    #[test]
    fn blank_or_non_http_logo_urls_are_ignored() {
        for url in ["", "   ", "not a url", "ftp://example.test/logo.jpg"] {
            let body = response_with_images(serde_json::json!([
                { "coverType": "Clearlogo", "url": url }
            ]));
            assert_eq!(parse_artwork(&body).unwrap().logo, None, "{url:?}");
        }
    }

    #[test]
    fn parses_the_imdb_id_mapping_and_validates_it() {
        let body = serde_json::json!({
            "images": [],
            "mappings": { "imdb_id": " TT2560140 " }
        })
        .to_string();
        assert_eq!(
            parse_artwork(&body).unwrap(),
            AniZipArtwork {
                logo: None,
                imdb_id: Some("tt2560140".to_string()),
            }
        );

        for raw in ["", "not-an-id", "tt", "ttabc", "nm1234567"] {
            let body = serde_json::json!({
                "images": [],
                "mappings": { "imdb_id": raw }
            })
            .to_string();
            assert_eq!(parse_artwork(&body).unwrap().imdb_id, None, "{raw:?}");
        }
    }

    #[test]
    fn negative_cache_entries_expire_after_the_refresh_window() {
        let fetched_at = 1_000_000;
        assert!(!negative_is_stale(fetched_at, fetched_at));
        assert!(!negative_is_stale(
            fetched_at,
            fetched_at + NEGATIVE_CACHE_TTL_SECS - 1
        ));
        assert!(negative_is_stale(
            fetched_at,
            fetched_at + NEGATIVE_CACHE_TTL_SECS
        ));
        // A clock that moved backwards must not suppress a retry forever.
        assert!(negative_is_stale(fetched_at, fetched_at - 1));
    }

    #[test]
    fn cache_round_trips_positive_and_negative_results() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("logos_cache.json");
        {
            let cache = ClearLogoCache::at(&path);
            cache.store(16498, Some(LOGO_URL.to_string()), 100);
            cache.store(21, None, 100);
        }

        let reloaded = ClearLogoCache::at(&path);
        assert_eq!(
            reloaded.get_fresh(16498, 200),
            Some(Some(LOGO_URL.to_string()))
        );
        assert_eq!(reloaded.get_fresh(21, 200), Some(None));
        // The negative entry gets a retry once its window has passed, while
        // the positive entry stays cached.
        assert_eq!(reloaded.get_fresh(21, 100 + NEGATIVE_CACHE_TTL_SECS), None);
        assert_eq!(
            reloaded.get_fresh(16498, 100 + NEGATIVE_CACHE_TTL_SECS * 10),
            Some(Some(LOGO_URL.to_string()))
        );
    }

    #[test]
    fn corrupt_cache_reads_as_empty() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("logos_cache.json");
        std::fs::write(&path, "{ not json").unwrap();

        let cache = ClearLogoCache::at(&path);
        assert_eq!(cache.get_fresh(16498, 100), None);
    }

    #[tokio::test]
    async fn resolves_logo_and_caches_it_on_disk() {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/mappings"))
            .and(query_param("anilist_id", "16498"))
            .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({
                "images": [
                    { "coverType": "Poster", "url": "https://example.test/poster.jpg" },
                    { "coverType": "Clearlogo", "url": LOGO_URL }
                ]
            })))
            .expect(1)
            .mount(&server)
            .await;

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("nested").join("logos_cache.json");
        let service = ClearLogoService::with_client_and_cache(
            AniZipClient::with_endpoint(format!("{}/mappings", server.uri())),
            &path,
        );

        assert_eq!(
            service.resolve(16498).await.unwrap().as_deref(),
            Some(LOGO_URL)
        );
        // A second open answers from the cache rather than the server.
        assert_eq!(
            service.resolve(16498).await.unwrap().as_deref(),
            Some(LOGO_URL)
        );
        assert!(path.exists());
        assert!(std::fs::read_to_string(&path).unwrap().contains(LOGO_URL));
    }

    #[tokio::test]
    async fn caches_a_missing_mapping_as_no_logo() {
        let servers = ArtworkServers::start().await;
        Mock::given(method("GET"))
            .and(path("/mappings"))
            .respond_with(ResponseTemplate::new(404))
            .expect(1)
            .mount(&servers.anizip)
            .await;
        mount_anilist_body(
            &servers.anilist,
            serde_json::json!({ "data": { "Media": null } }),
        )
        .await;

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("logos_cache.json");
        let service = servers.service(&path);

        assert_eq!(service.resolve(999_999).await.unwrap(), None);
        assert_eq!(service.resolve(999_999).await.unwrap(), None);
        let cache = ClearLogoCache::at(&path);
        assert_eq!(cache.get_fresh(999_999, unix_now()), Some(None));
    }

    #[tokio::test]
    async fn transient_failures_are_not_cached() {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/mappings"))
            .respond_with(ResponseTemplate::new(503).set_body_string("try again"))
            .mount(&server)
            .await;

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("logos_cache.json");
        let service = ClearLogoService::with_client_and_cache(
            AniZipClient::with_endpoint(format!("{}/mappings", server.uri())),
            &path,
        );

        assert!(service.resolve(16498).await.is_err());
        assert_eq!(ClearLogoCache::at(&path).get_fresh(16498, unix_now()), None);
        assert!(!path.exists());
    }

    const IMDB_ID: &str = "tt2560140";
    const METAHUB_LOGO_PATH: &str = "/logo/medium/tt2560140/img.png";

    struct ArtworkServers {
        anizip: MockServer,
        metahub: MockServer,
        anilist: MockServer,
        cinemeta: MockServer,
    }

    impl ArtworkServers {
        async fn start() -> Self {
            Self {
                anizip: MockServer::start().await,
                metahub: MockServer::start().await,
                anilist: MockServer::start().await,
                cinemeta: MockServer::start().await,
            }
        }

        fn service(&self, path: impl Into<PathBuf>) -> ClearLogoService {
            ClearLogoService::with_all_clients_and_cache(
                AniZipClient::with_endpoint(format!("{}/mappings", self.anizip.uri())),
                MetaHubClient::with_base_url(self.metahub.uri()),
                AniListLookupClient::with_endpoint(self.anilist.uri()),
                CinemetaClient::with_base_url(self.cinemeta.uri()),
                path,
            )
        }
    }

    async fn mount_anizip_body(server: &MockServer, body: serde_json::Value) {
        Mock::given(method("GET"))
            .and(path("/mappings"))
            .respond_with(ResponseTemplate::new(200).set_body_json(body))
            .mount(server)
            .await;
    }

    async fn mount_anilist_body(server: &MockServer, body: serde_json::Value) {
        Mock::given(method("POST"))
            .and(path("/"))
            .respond_with(ResponseTemplate::new(200).set_body_json(body))
            .mount(server)
            .await;
    }

    async fn mount_cinemeta_results(
        server: &MockServer,
        kind: &str,
        encoded_title: &str,
        metas: serde_json::Value,
    ) {
        Mock::given(method("GET"))
            .and(path(format!(
                "/catalog/{kind}/top/search={encoded_title}.json"
            )))
            .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({
                "metas": metas
            })))
            .mount(server)
            .await;
    }

    async fn mount_metahub_logo(server: &MockServer, status: u16, content_type: &str) {
        mount_metahub_logo_for(server, IMDB_ID, status, content_type, None).await;
    }

    async fn mount_metahub_logo_expecting(
        server: &MockServer,
        status: u16,
        content_type: &str,
        expect: Option<u64>,
    ) {
        mount_metahub_logo_for(server, IMDB_ID, status, content_type, expect).await;
    }

    async fn mount_metahub_logo_for(
        server: &MockServer,
        imdb_id: &str,
        status: u16,
        content_type: &str,
        expect: Option<u64>,
    ) {
        let mut mock = Mock::given(method("HEAD"))
            .and(path(format!("/logo/medium/{imdb_id}/img.png")))
            .respond_with(
                ResponseTemplate::new(status).insert_header("content-type", content_type),
            );
        if let Some(expect) = expect {
            mock = mock.expect(expect);
        }
        mock.mount(server).await;
    }

    fn anilist_metadata(
        titles: serde_json::Value,
        year: u32,
        format: &str,
        external_links: serde_json::Value,
    ) -> serde_json::Value {
        serde_json::json!({
            "data": {
                "Media": {
                    "title": titles,
                    "startDate": { "year": year },
                    "seasonYear": year,
                    "format": format,
                    "externalLinks": external_links
                }
            }
        })
    }

    #[tokio::test]
    async fn anizip_logo_wins_and_metahub_is_not_called() {
        let servers = ArtworkServers::start().await;
        mount_anizip_body(
            &servers.anizip,
            serde_json::json!({
                "images": [{ "coverType": "Clearlogo", "url": LOGO_URL }],
                "mappings": { "imdb_id": IMDB_ID }
            }),
        )
        .await;
        mount_metahub_logo_expecting(&servers.metahub, 200, "image/png", Some(0)).await;

        let dir = tempfile::tempdir().unwrap();
        let service = servers.service(dir.path().join("logos_cache.json"));

        assert_eq!(
            service.resolve(16498).await.unwrap().as_deref(),
            Some(LOGO_URL)
        );
        servers.metahub.verify().await;
    }

    #[tokio::test]
    async fn falls_back_to_metahub_when_anizip_has_no_logo() {
        let servers = ArtworkServers::start().await;
        mount_anizip_body(
            &servers.anizip,
            serde_json::json!({
                "images": [{ "coverType": "Poster", "url": "https://example.test/poster.jpg" }],
                "mappings": { "imdb_id": IMDB_ID }
            }),
        )
        .await;
        mount_metahub_logo(&servers.metahub, 200, "image/png").await;

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("logos_cache.json");
        let service = servers.service(&path);
        let expected = format!("{}{}", servers.metahub.uri(), METAHUB_LOGO_PATH);

        assert_eq!(
            service.resolve(16498).await.unwrap().as_deref(),
            Some(expected.as_str())
        );
        // Cached: a second resolve does not request MetaHub again.
        assert_eq!(
            service.resolve(16498).await.unwrap().as_deref(),
            Some(expected.as_str())
        );
        assert!(std::fs::read_to_string(&path).unwrap().contains(&expected));
    }

    #[tokio::test]
    async fn missing_or_invalid_imdb_id_uses_title_lookup_then_caches_no_logo() {
        let servers = ArtworkServers::start().await;
        mount_anizip_body(
            &servers.anizip,
            serde_json::json!({
                "images": [],
                "mappings": { "imdb_id": "not-an-id" }
            }),
        )
        .await;
        mount_anilist_body(
            &servers.anilist,
            anilist_metadata(
                serde_json::json!({
                    "romaji": "Unknown Work",
                    "english": "Unknown Work",
                    "native": "Unknown Work",
                    "userPreferred": "Unknown Work"
                }),
                2026,
                "ONA",
                serde_json::json!([]),
            ),
        )
        .await;
        mount_cinemeta_results(
            &servers.cinemeta,
            "series",
            "Unknown%20Work",
            serde_json::json!([]),
        )
        .await;
        mount_metahub_logo_expecting(&servers.metahub, 200, "image/png", Some(0)).await;

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("logos_cache.json");
        let service = servers.service(&path);

        assert_eq!(service.resolve(16498).await.unwrap(), None);
        assert_eq!(service.resolve(16498).await.unwrap(), None);
        assert_eq!(
            ClearLogoCache::at(&path).get_fresh(16498, unix_now()),
            Some(None)
        );
        servers.metahub.verify().await;
    }

    #[tokio::test]
    async fn metahub_404_is_cached_as_no_logo() {
        let servers = ArtworkServers::start().await;
        mount_anizip_body(
            &servers.anizip,
            serde_json::json!({
                "images": [],
                "mappings": { "imdb_id": IMDB_ID }
            }),
        )
        .await;
        mount_metahub_logo(&servers.metahub, 404, "text/plain").await;

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("logos_cache.json");
        let service = servers.service(&path);

        assert_eq!(service.resolve(16498).await.unwrap(), None);
        assert_eq!(service.resolve(16498).await.unwrap(), None);
        assert_eq!(
            ClearLogoCache::at(&path).get_fresh(16498, unix_now()),
            Some(None)
        );
    }

    #[tokio::test]
    async fn metahub_transient_failure_is_not_cached() {
        let servers = ArtworkServers::start().await;
        mount_anizip_body(
            &servers.anizip,
            serde_json::json!({
                "images": [],
                "mappings": { "imdb_id": IMDB_ID }
            }),
        )
        .await;
        mount_metahub_logo(&servers.metahub, 503, "text/plain").await;

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("logos_cache.json");
        let service = servers.service(&path);

        assert!(service.resolve(16498).await.is_err());
        assert_eq!(ClearLogoCache::at(&path).get_fresh(16498, unix_now()), None);
        assert!(!path.exists());
    }

    #[tokio::test]
    async fn metahub_non_image_response_is_not_cached() {
        let servers = ArtworkServers::start().await;
        mount_anizip_body(
            &servers.anizip,
            serde_json::json!({
                "images": [],
                "mappings": { "imdb_id": IMDB_ID }
            }),
        )
        .await;
        mount_metahub_logo(&servers.metahub, 200, "text/html").await;

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("logos_cache.json");
        let service = servers.service(&path);

        assert!(service.resolve(16498).await.is_err());
        assert_eq!(ClearLogoCache::at(&path).get_fresh(16498, unix_now()), None);
    }

    #[tokio::test]
    async fn legacy_negative_cache_entry_gets_one_fallback_check() {
        let servers = ArtworkServers::start().await;
        mount_anizip_body(
            &servers.anizip,
            serde_json::json!({
                "images": [],
                "mappings": { "imdb_id": IMDB_ID }
            }),
        )
        .await;
        mount_metahub_logo(&servers.metahub, 200, "image/png").await;

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("logos_cache.json");
        // Schema from the first MetaHub implementation: freshly cached
        // negative with fallbackChecked but no fallbackVersion. It must be
        // retried so the added AniList/Cinemeta stage can run.
        std::fs::write(
            &path,
            serde_json::json!({
                "16498": { "url": null, "fetchedAt": unix_now(), "fallbackChecked": true }
            })
            .to_string(),
        )
        .unwrap();

        let service = servers.service(&path);
        let expected = format!("{}{}", servers.metahub.uri(), METAHUB_LOGO_PATH);
        assert_eq!(
            service.resolve(16498).await.unwrap().as_deref(),
            Some(expected.as_str())
        );
    }

    #[tokio::test]
    async fn fool_night_style_fallback_uses_anilist_and_cinemeta() {
        let servers = ArtworkServers::start().await;
        // AniZip knows the work (mapping is present) but has neither artwork
        // nor an IMDb id, as happens for Fool Night.
        mount_anizip_body(
            &servers.anizip,
            serde_json::json!({
                "episodes": {},
                "images": [],
                "mappings": {
                    "anilist_id": 213457,
                    "kitsu_id": 50792,
                    "mal_id": 64459,
                    "imdb_id": null,
                    "thetvdb_id": null
                }
            }),
        )
        .await;
        mount_anilist_body(
            &servers.anilist,
            anilist_metadata(
                serde_json::json!({
                    "romaji": "Fool Night",
                    "english": "Fool Night",
                    "native": "フールナイト",
                    "userPreferred": "Fool Night"
                }),
                2026,
                "ONA",
                serde_json::json!([
                    { "site": "Official Site", "url": "https://www.foolnight.com/" }
                ]),
            ),
        )
        .await;
        mount_cinemeta_results(
            &servers.cinemeta,
            "series",
            "Fool%20Night",
            serde_json::json!([
                { "id": "tt43613803", "name": "Fool Night", "releaseInfo": "2026", "type": "series" }
            ]),
        )
        .await;
        mount_metahub_logo_for(&servers.metahub, "tt43613803", 200, "image/png", Some(1)).await;

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("logos_cache.json");
        let service = servers.service(&path);
        let expected = format!("{}/logo/medium/tt43613803/img.png", servers.metahub.uri());

        assert_eq!(
            service.resolve(213457).await.unwrap().as_deref(),
            Some(expected.as_str())
        );
        assert_eq!(
            service.resolve(213457).await.unwrap().as_deref(),
            Some(expected.as_str())
        );
        servers.metahub.verify().await;
    }

    #[tokio::test]
    async fn anilist_external_imdb_link_skips_cinemeta_search() {
        let servers = ArtworkServers::start().await;
        mount_anizip_body(
            &servers.anizip,
            serde_json::json!({
                "images": [],
                "mappings": { "imdb_id": null }
            }),
        )
        .await;
        mount_anilist_body(
            &servers.anilist,
            anilist_metadata(
                serde_json::json!({
                    "romaji": "Some Anime",
                    "english": "Some Anime",
                    "native": null,
                    "userPreferred": "Some Anime"
                }),
                2020,
                "TV",
                serde_json::json!([
                    { "site": "IMDb", "url": "https://www.imdb.com/title/tt2560140/" }
                ]),
            ),
        )
        .await;
        // No Cinemeta route is mounted: any request there would fail the resolve.
        mount_metahub_logo(&servers.metahub, 200, "image/png").await;

        let dir = tempfile::tempdir().unwrap();
        let service = servers.service(dir.path().join("logos_cache.json"));
        let expected = format!("{}{}", servers.metahub.uri(), METAHUB_LOGO_PATH);

        assert_eq!(
            service.resolve(16498).await.unwrap().as_deref(),
            Some(expected.as_str())
        );
    }

    #[tokio::test]
    async fn cinemeta_mismatch_is_not_used_as_a_logo() {
        let servers = ArtworkServers::start().await;
        mount_anizip_body(
            &servers.anizip,
            serde_json::json!({
                "images": [],
                "mappings": { "imdb_id": null }
            }),
        )
        .await;
        mount_anilist_body(
            &servers.anilist,
            anilist_metadata(
                serde_json::json!({
                    "romaji": "Fool Night",
                    "english": "Fool Night",
                    "native": null,
                    "userPreferred": "Fool Night"
                }),
                2026,
                "ONA",
                serde_json::json!([]),
            ),
        )
        .await;
        mount_cinemeta_results(
            &servers.cinemeta,
            "series",
            "Fool%20Night",
            serde_json::json!([
                { "id": "tt9999999", "name": "Fool Night", "releaseInfo": "1999", "type": "series" }
            ]),
        )
        .await;
        mount_metahub_logo_for(&servers.metahub, "tt9999999", 200, "image/png", Some(0)).await;

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("logos_cache.json");
        let service = servers.service(&path);

        assert_eq!(service.resolve(16498).await.unwrap(), None);
        assert_eq!(
            ClearLogoCache::at(&path).get_fresh(16498, unix_now()),
            Some(None)
        );
        servers.metahub.verify().await;
    }

    #[tokio::test]
    async fn cinemeta_transient_failure_is_not_cached() {
        let servers = ArtworkServers::start().await;
        mount_anizip_body(
            &servers.anizip,
            serde_json::json!({
                "images": [],
                "mappings": { "imdb_id": null }
            }),
        )
        .await;
        mount_anilist_body(
            &servers.anilist,
            anilist_metadata(
                serde_json::json!({
                    "romaji": "Fool Night",
                    "english": "Fool Night",
                    "native": null,
                    "userPreferred": "Fool Night"
                }),
                2026,
                "ONA",
                serde_json::json!([]),
            ),
        )
        .await;
        Mock::given(method("GET"))
            .and(path("/catalog/series/top/search=Fool%20Night.json"))
            .respond_with(ResponseTemplate::new(503).set_body_string("try again"))
            .mount(&servers.cinemeta)
            .await;

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("logos_cache.json");
        let service = servers.service(&path);

        assert!(service.resolve(16498).await.is_err());
        assert_eq!(ClearLogoCache::at(&path).get_fresh(16498, unix_now()), None);
        assert!(!path.exists());
    }

    #[tokio::test]
    async fn anilist_transient_failure_is_not_cached() {
        let servers = ArtworkServers::start().await;
        mount_anizip_body(
            &servers.anizip,
            serde_json::json!({
                "images": [],
                "mappings": { "imdb_id": null }
            }),
        )
        .await;
        Mock::given(method("POST"))
            .and(path("/"))
            .respond_with(ResponseTemplate::new(503).set_body_string("try again"))
            .mount(&servers.anilist)
            .await;

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("logos_cache.json");
        let service = servers.service(&path);

        assert!(service.resolve(16498).await.is_err());
        assert_eq!(ClearLogoCache::at(&path).get_fresh(16498, unix_now()), None);
        assert!(!path.exists());
    }

    #[test]
    fn imdb_ids_are_extracted_from_links_and_path_encoding_works() {
        assert_eq!(
            imdb_id_from_url("https://www.imdb.com/title/tt43613803/?ref_=fn").as_deref(),
            Some("tt43613803")
        );
        assert_eq!(imdb_id_from_url("https://example.test/no-id"), None);
        assert_eq!(encode_path_component("Fool Night"), "Fool%20Night");
        assert_eq!(encode_path_component("Steins;Gate"), "Steins%3BGate");
    }
}
