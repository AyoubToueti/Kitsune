//! The contract between Kitsune and its WASM extensions.
//!
//! An extension is a directory holding `manifest.json` ([`Manifest`]) and
//! `extension.wasm`. The module exports `search`, which takes a query string
//! and returns a JSON array of [`RawRelease`]. It reaches the network only
//! through the host function `kitsune_http_get(url) -> body`.
//!
//! Extensions report what a site said. Parsing release names, ranking and
//! building magnets stay in the app.

pub mod util;

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

/// Bumped on any incompatible change to this file or to the host functions.
pub const API_VERSION: u32 = 1;

/// The contents of an extension's `manifest.json`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Manifest {
    /// Lowercase letters, digits and `-`. Stored on every release it returns.
    pub id: String,
    pub name: String,
    pub version: String,
    pub api_version: u32,
    /// Exact host names the extension may contact. No wildcards.
    pub allowed_hosts: Vec<String>,
    /// Values the extension can read, such as a mirror's address.
    #[serde(default)]
    pub config: BTreeMap<String, String>,
}

/// One search result, as the site described it.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct RawRelease {
    pub title: String,
    /// The BitTorrent v1 info hash.
    pub info_hash: String,
    #[serde(default)]
    pub trackers: Vec<String>,
    /// Must be on one of the manifest's `allowed_hosts`, or it is dropped.
    #[serde(default)]
    pub torrent_url: Option<String>,
    #[serde(default)]
    pub size_bytes: Option<u64>,
    #[serde(default)]
    pub seeders: Option<u32>,
    #[serde(default)]
    pub leechers: Option<u32>,
    /// Unix seconds.
    #[serde(default)]
    pub published_at: Option<i64>,
    #[serde(default)]
    pub trusted: bool,
}

/// The list of published extensions the app updates from.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Index {
    pub extensions: Vec<IndexEntry>,
}

/// One published extension. The manifest travels in the index, so a site that
/// moves to a new domain needs no app release either.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct IndexEntry {
    /// `version` must be semantic (`1.2.3`): only a newer one is installed.
    pub manifest: Manifest,
    /// Where to download `extension.wasm`.
    pub url: String,
    /// Hex SHA-256 of that file.
    pub sha256: String,
}
