//! Nyaa as a Kitsune extension: build the RSS URL, fetch it, map the items.
//!
//! The parser is the app's `indexer::nyaa` parser. Only "Anime /
//! English-translated" (`c=1_2`) is queried.

use extism_pdk::*;
use kitsune_ext_api::RawRelease;
use quick_xml::events::Event;
use quick_xml::Reader;

#[host_fn]
extern "ExtismHost" {
    fn kitsune_http_get(url: String) -> String;
}

/// Public trackers, so peer discovery does not depend on DHT alone.
const TRACKERS: &[&str] = &[
    "udp://tracker.opentrackr.org:1337/announce",
    "udp://open.tracker.cl:1337/announce",
    "udp://9.rarbg.com:2810/announce",
    "udp://tracker.openbittorrent.com:6969/announce",
];

/// The extension's one export.
#[plugin_fn]
pub fn search(query: String) -> FnResult<Json<Vec<RawRelease>>> {
    let endpoint = config::get("endpoint")?.unwrap_or_else(|| "https://nyaa.si".into());
    let url = format!(
        "{}/?page=rss&q={}&c=1_2&f=0",
        endpoint.trim_end_matches('/'),
        encode_component(query.trim()),
    );
    // SAFETY: the host provides this import with exactly this signature.
    let body = unsafe { kitsune_http_get(url)? };
    let items = parse_rss(&body).map_err(Error::msg)?;
    Ok(Json(items.into_iter().map(to_raw).collect()))
}

fn to_raw(item: NyaaItem) -> RawRelease {
    RawRelease {
        size_bytes: parse_size(&item.size),
        title: item.title,
        info_hash: item.info_hash,
        trackers: TRACKERS.iter().map(|t| t.to_string()).collect(),
        torrent_url: Some(item.torrent_url).filter(|url| !url.is_empty()),
        seeders: item.seeders,
        leechers: item.leechers,
        published_at: item.published_at,
        trusted: item.trusted,
    }
}

/// One `<item>` from the Nyaa RSS feed, before it is turned into a release.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
struct NyaaItem {
    title: String,
    /// The torrent's info hash, hex. Empty when the feed omitted it.
    info_hash: String,
    /// Direct `.torrent` download URL, as the feed's `<link>` spelled it.
    ///
    /// Empty when the feed omitted it. Kept apart from the info hash because
    /// the two are not interchangeable: the link is a URL the UI can save,
    /// while the hash is what a magnet is built from.
    torrent_url: String,
    /// Display size as the feed spelled it, e.g. "1.4 GiB".
    size: String,
    seeders: Option<u32>,
    leechers: Option<u32>,
    /// When the torrent was posted, as unix seconds.
    ///
    /// Parsed from the feed's `<pubDate>` (RFC 2822). `None` when the element
    /// is missing or unparseable, so a bad date never discards the release --
    /// the list can still sort on every other field.
    published_at: Option<i64>,
    /// Nyaa's "trusted uploader" flag.
    trusted: bool,
}

/// Percent-encode one query-string component per RFC 3986.
///
/// Only the unreserved set (letters, digits, `-`, `_`, `.`, `~`) is left
/// alone; everything else, including a space and every multi-byte UTF-8
/// character, is encoded byte by byte. That last part matters: a romaji title
/// with a macron or a CJK title must not be sent raw.
fn encode_component(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for byte in input.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(byte as char)
            }
            other => out.push_str(&format!("%{other:02X}")),
        }
    }
    out
}

/// Parse the Nyaa RSS feed into items.
///
/// Namespaced elements (`nyaa:seeders`) are matched on their full local name,
/// since the feed always uses the `nyaa` prefix. A feed with an unexpected
/// element is ignored rather than failing the whole parse: a missing field is
/// recoverable, a discarded result set is not.
fn parse_rss(xml: &str) -> Result<Vec<NyaaItem>, String> {
    let mut reader = Reader::from_str(xml);
    reader.config_mut().trim_text(true);

    let mut items = Vec::new();
    let mut current: Option<NyaaItem> = None;
    let mut field: Option<String> = None;

    loop {
        let event = reader.read_event().map_err(|e| e.to_string())?;

        match event {
            Event::Start(element) => {
                let name = local_name(element.name().as_ref());
                match name.as_str() {
                    "item" => current = Some(NyaaItem::default()),
                    "title" | "link" | "pubDate" | "nyaa:infoHash" | "nyaa:size"
                    | "nyaa:seeders" | "nyaa:leechers" | "nyaa:trusted" => {
                        field = Some(name);
                    }
                    _ => {}
                }
            }
            Event::Text(text) => {
                let Some(name) = field.as_deref() else {
                    continue;
                };
                let Some(item) = current.as_mut() else {
                    continue;
                };

                let value = text.unescape().map_err(|e| e.to_string())?.into_owned();

                match name {
                    "title" => item.title = value,
                    // The channel also carries a `<link>`, but `current` is
                    // only set inside an `<item>`, so a channel-level link is
                    // ignored rather than mistaken for a torrent URL.
                    "link" => item.torrent_url = value.trim().to_string(),
                    "pubDate" => item.published_at = parse_rfc2822_utc(value.trim()),
                    "nyaa:infoHash" => item.info_hash = value.trim().to_ascii_lowercase(),
                    "nyaa:size" => item.size = value,
                    "nyaa:seeders" => item.seeders = value.trim().parse().ok(),
                    "nyaa:leechers" => item.leechers = value.trim().parse().ok(),
                    "nyaa:trusted" => item.trusted = value.trim().eq_ignore_ascii_case("yes"),
                    _ => {}
                }
            }
            Event::End(element) => {
                let name = local_name(element.name().as_ref());
                match name.as_str() {
                    "item" => {
                        if let Some(item) = current.take() {
                            items.push(item);
                        }
                    }
                    "title" | "link" | "pubDate" | "nyaa:infoHash" | "nyaa:size"
                    | "nyaa:seeders" | "nyaa:leechers" | "nyaa:trusted" => field = None,
                    _ => {}
                }
            }
            Event::Eof => break,
            _ => {}
        }
    }

    // `quick-xml` reports a truncated document as a plain end of input rather
    // than an error, so an item or field still open here means the feed was
    // cut off mid-element. Failing loudly beats returning the items that
    // happened to complete, which would silently drop the rest of the feed.
    if current.is_some() || field.is_some() {
        return Err("unexpected end of input inside an element".to_string());
    }

    Ok(items)
}

/// The element name as a `String`, matching the feed's prefixed spelling.
fn local_name(raw: &[u8]) -> String {
    String::from_utf8_lossy(raw).into_owned()
}

/// Parse an RFC 2822 timestamp into unix seconds.
///
/// The feed spells dates like `Tue, 13 Oct 2026 20:13:27 -0000`. Hand-rolled
/// rather than pulling in a date crate: the grammar here is fixed and narrow,
/// and the rest of this module already parses by hand (`parse_size`,
/// `encode_component`).
///
/// Returns `None` for anything unexpected, so a malformed date degrades to "no
/// date" instead of discarding the release.
fn parse_rfc2822_utc(input: &str) -> Option<i64> {
    // Drop the optional weekday prefix ("Tue, "). Splitting on the comma and
    // taking the tail keeps this independent of which weekday name is used.
    let rest = match input.split_once(',') {
        Some((_, tail)) => tail.trim(),
        None => input.trim(),
    };

    let mut parts = rest.split_whitespace();
    let day: i64 = parts.next()?.parse().ok()?;
    let month = month_number(parts.next()?)?;
    let year: i64 = parts.next()?.parse().ok()?;
    let clock = parts.next()?;
    // Some feeds omit the zone; treat that as UTC rather than failing.
    let zone = parts.next().unwrap_or("+0000");

    let mut hms = clock.split(':');
    let hour: i64 = hms.next()?.parse().ok()?;
    let minute: i64 = hms.next()?.parse().ok()?;
    // Seconds are optional in RFC 2822; a missing one means :00.
    let second: i64 = match hms.next() {
        Some(s) => s.parse().ok()?,
        None => 0,
    };

    if !(1..=31).contains(&day)
        || !(0..=23).contains(&hour)
        || !(0..=59).contains(&minute)
        || !(0..=60).contains(&second)
    {
        return None;
    }

    let offset_secs = parse_zone_offset(zone)?;

    let days = days_from_civil(year, month, day);
    Some(days * 86_400 + hour * 3600 + minute * 60 + second - offset_secs)
}

/// The month number for a three-letter English month name.
fn month_number(name: &str) -> Option<i64> {
    let lower = name.to_ascii_lowercase();
    let index = [
        "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec",
    ]
    .iter()
    .position(|month| *month == lower)?;
    Some(index as i64 + 1)
}

/// The zone offset in seconds east of UTC, from `+HHMM`, `-HHMM` or `+HH:MM`.
///
/// The named zones RFC 2822 also allows ("GMT", "UT") are treated as UTC;
/// anything else is rejected rather than silently mis-dated.
fn parse_zone_offset(zone: &str) -> Option<i64> {
    if zone.eq_ignore_ascii_case("gmt") || zone.eq_ignore_ascii_case("ut") {
        return Some(0);
    }

    let sign = match zone.as_bytes().first()? {
        b'+' => 1,
        b'-' => -1,
        _ => return None,
    };
    let digits: String = zone[1..].chars().filter(|c| *c != ':').collect();
    if digits.len() != 4 || !digits.chars().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let hours: i64 = digits[..2].parse().ok()?;
    let minutes: i64 = digits[2..].parse().ok()?;
    if hours > 23 || minutes > 59 {
        return None;
    }
    Some(sign * (hours * 3600 + minutes * 60))
}

/// Days since the Unix epoch for a civil date (Howard Hinnant's algorithm).
///
/// Avoids a leap-year table by shifting the year to start in March, which puts
/// the leap day at the END of the shifted year and makes the month arithmetic
/// uniform.
fn days_from_civil(year: i64, month: i64, day: i64) -> i64 {
    let y = if month <= 2 { year - 1 } else { year };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let year_of_era = y - era * 400;
    let shifted_month = (month + 9) % 12;
    let day_of_year = (153 * shifted_month + 2) / 5 + day - 1;
    let day_of_era = year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year;
    era * 146_097 + day_of_era - 719_468
}

/// Parse a human size such as `1.4 GiB` or `750 MiB` into bytes.
///
/// Returns `None` for anything that is not a number followed by a known unit,
/// because a wrong size would mislead the viewer more than an absent one.
fn parse_size(size: &str) -> Option<u64> {
    let mut parts = size.split_whitespace();
    let number: f64 = parts.next()?.parse().ok()?;
    let unit = parts.next()?.to_ascii_lowercase();

    let multiplier: f64 = match unit.as_str() {
        "b" => 1.0,
        "kib" | "kb" => 1024.0,
        "mib" | "mb" => 1024.0 * 1024.0,
        "gib" | "gb" => 1024.0 * 1024.0 * 1024.0,
        "tib" | "tb" => 1024.0 * 1024.0 * 1024.0 * 1024.0,
        _ => return None,
    };

    Some((number * multiplier).round() as u64)
}
