//! nekoBT through its public JSON API (`/api/v1/torrents/search`). The wiki
//! reserves the Torznab API for automation software.

use extism_pdk::*;
use kitsune_ext_api::util::{parse_magnet, without_episode};
use kitsune_ext_api::RawRelease;
use serde::Deserialize;
use serde_json::Value;

#[host_fn]
extern "ExtismHost" {
    fn kitsune_http_get(url: String) -> String;
}

#[derive(Deserialize)]
struct Reply {
    data: Option<Data>,
}

#[derive(Deserialize)]
struct Data {
    results: Vec<Torrent>,
}

#[derive(Deserialize)]
struct Torrent {
    title: String,
    magnet: Option<String>,
    // The API sends numbers as strings; either is accepted.
    #[serde(default)]
    filesize: Value,
    #[serde(default)]
    seeders: Value,
    #[serde(default)]
    leechers: Value,
    /// Unix milliseconds.
    #[serde(default)]
    uploaded_at: Value,
    #[serde(default)]
    deleted: Value,
    #[serde(default)]
    hidden: Value,
}

fn number(value: &Value) -> Option<u64> {
    value
        .as_u64()
        .or_else(|| value.as_str().and_then(|text| text.parse().ok()))
}

fn to_raw(torrent: Torrent) -> Option<RawRelease> {
    if torrent.deleted.as_bool() == Some(true) || torrent.hidden.as_bool() == Some(true) {
        return None;
    }
    let magnet = parse_magnet(torrent.magnet.as_deref()?)?;
    Some(RawRelease {
        title: torrent.title,
        info_hash: magnet.info_hash,
        trackers: magnet.trackers,
        size_bytes: number(&torrent.filesize),
        seeders: number(&torrent.seeders).and_then(|n| n.try_into().ok()),
        leechers: number(&torrent.leechers).and_then(|n| n.try_into().ok()),
        published_at: number(&torrent.uploaded_at).map(|ms| (ms / 1000) as i64),
        ..RawRelease::default()
    })
}

fn fetch(endpoint: &str, query: &str) -> FnResult<Vec<RawRelease>> {
    let query: String = query
        .bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' => {
                char::from(b).to_string()
            }
            _ => format!("%{b:02X}"),
        })
        .collect();
    let url = format!("{endpoint}/api/v1/torrents/search?query={query}&sort_by=best&limit=100");
    // SAFETY: the host provides this import with exactly this signature.
    let body = unsafe { kitsune_http_get(url)? };
    let reply: Reply = serde_json::from_str(&body)?;
    let data = reply
        .data
        .ok_or_else(|| Error::msg("nekoBT returned no data"))?;
    Ok(data.results.into_iter().filter_map(to_raw).collect())
}

#[plugin_fn]
pub fn search(query: String) -> FnResult<Json<Vec<RawRelease>>> {
    let endpoint = config::get("endpoint")?.unwrap_or_else(|| "https://nekobt.to".into());
    let endpoint = endpoint.trim_end_matches('/');
    let mut found = fetch(endpoint, query.trim())?;
    if found.is_empty() {
        if let Some(title) = without_episode(&query) {
            found = fetch(endpoint, &title)?;
        }
    }
    Ok(Json(found))
}
