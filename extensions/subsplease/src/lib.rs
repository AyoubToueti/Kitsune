//! SubsPlease through the JSON search its own site uses. It reports no seeder
//! counts, and lists each episode once per resolution.

use chrono::DateTime;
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
struct Episode {
    #[serde(default)]
    show: String,
    #[serde(default)]
    episode: String,
    #[serde(default)]
    release_date: String,
    downloads: Vec<Download>,
}

#[derive(Deserialize)]
struct Download {
    res: String,
    magnet: String,
}

fn parse(body: &str) -> Result<Vec<RawRelease>, serde_json::Error> {
    // An object keyed by episode, or `[]` when nothing matched.
    let Value::Object(entries) = serde_json::from_str(body)? else {
        return Ok(Vec::new());
    };
    let mut found = Vec::new();
    for (_, entry) in entries {
        let Ok(episode) = serde_json::from_value::<Episode>(entry) else {
            continue;
        };
        let published_at = DateTime::parse_from_rfc2822(&episode.release_date)
            .ok()
            .map(|date| date.timestamp());
        for download in episode.downloads {
            let Some(magnet) = parse_magnet(&download.magnet) else {
                continue;
            };
            // The file name carries the group and resolution the app parses.
            let title = magnet.name.unwrap_or_else(|| {
                format!(
                    "[SubsPlease] {} - {} ({}p)",
                    episode.show, episode.episode, download.res
                )
            });
            found.push(RawRelease {
                title,
                info_hash: magnet.info_hash,
                trackers: magnet.trackers,
                size_bytes: magnet.size_bytes,
                published_at,
                // The group's own uploads.
                trusted: true,
                ..RawRelease::default()
            });
        }
    }
    Ok(found)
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
    let url = format!("{endpoint}/api/?f=search&tz=UTC&s={query}");
    // SAFETY: the host provides this import with exactly this signature.
    let body = unsafe { kitsune_http_get(url)? };
    Ok(parse(&body)?)
}

#[plugin_fn]
pub fn search(query: String) -> FnResult<Json<Vec<RawRelease>>> {
    let endpoint = config::get("endpoint")?.unwrap_or_else(|| "https://subsplease.org".into());
    let endpoint = endpoint.trim_end_matches('/');
    let mut found = fetch(endpoint, query.trim())?;
    if found.is_empty() {
        if let Some(title) = without_episode(&query) {
            found = fetch(endpoint, &title)?;
        }
    }
    Ok(Json(found))
}
