//! Small helpers more than one extension needs. No dependencies.

/// The parts of a magnet link an extension reports.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Magnet {
    /// 40 lowercase hex characters, whichever form the link used.
    pub info_hash: String,
    pub name: Option<String>,
    pub size_bytes: Option<u64>,
    pub trackers: Vec<String>,
}

/// `None` unless the link carries a BitTorrent v1 hash.
pub fn parse_magnet(uri: &str) -> Option<Magnet> {
    let mut magnet = Magnet::default();
    for pair in uri.strip_prefix("magnet:?")?.split('&') {
        let Some((key, value)) = pair.split_once('=') else {
            continue;
        };
        match key {
            "xt" => {
                if let Some(hash) = value.strip_prefix("urn:btih:") {
                    magnet.info_hash = hex_hash(hash)?;
                }
            }
            "dn" => magnet.name = Some(percent_decode(&value.replace('+', " "))),
            "xl" => magnet.size_bytes = value.parse().ok(),
            "tr" => magnet.trackers.push(percent_decode(value)),
            _ => {}
        }
    }
    (!magnet.info_hash.is_empty()).then_some(magnet)
}

/// Accepts 40 hex characters or the 32-character base32 form.
fn hex_hash(hash: &str) -> Option<String> {
    if hash.len() == 40 && hash.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Some(hash.to_ascii_lowercase());
    }
    if hash.len() != 32 {
        return None;
    }
    let (mut buffer, mut bits, mut out) = (0u32, 0u32, String::new());
    for byte in hash.bytes() {
        let value = match byte.to_ascii_uppercase() {
            c @ b'A'..=b'Z' => c - b'A',
            c @ b'2'..=b'7' => c - b'2' + 26,
            _ => return None,
        };
        buffer = (buffer << 5) | u32::from(value);
        bits += 5;
        while bits >= 4 {
            bits -= 4;
            out.push(char::from_digit((buffer >> bits) & 0xf, 16)?);
        }
    }
    Some(out)
}

fn percent_decode(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        let escaped = (bytes[i] == b'%')
            .then(|| bytes.get(i + 1..i + 3))
            .flatten()
            .filter(|hex| hex.iter().all(u8::is_ascii_hexdigit))
            .and_then(|hex| std::str::from_utf8(hex).ok())
            .and_then(|hex| u8::from_str_radix(hex, 16).ok());
        match escaped {
            Some(byte) => {
                out.push(byte);
                i += 3;
            }
            None => {
                out.push(bytes[i]);
                i += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// `Show S01E05` or `Show 05` as `Show`, for a site that matches titles only.
/// `None` when there is no episode number to take off. The app filters the
/// results to the episode itself.
pub fn without_episode(query: &str) -> Option<String> {
    let (title, last) = query.trim().rsplit_once(' ')?;
    let digits = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
    let lower = last.to_ascii_lowercase();
    let numbered = digits(last) && last.len() <= 4;
    let coded = lower
        .strip_prefix('s')
        .and_then(|rest| rest.split_once('e'))
        .is_some_and(|(season, episode)| digits(season) && digits(episode));
    if !(numbered || coded) {
        return None;
    }
    let title = title.trim_end_matches([' ', '-']);
    // `Season 2` names the show, it is not an episode.
    let is_season = title.to_ascii_lowercase().ends_with(" season");
    (!title.is_empty() && !is_season).then(|| title.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_a_base32_magnet() {
        let magnet = parse_magnet(
            "magnet:?xt=urn:btih:ZK2QOSKNALV3CF4LHDZOTV567AUZZBXB&dn=%5BG%5D%20Show%20-%2005&xl=42&tr=udp%3A%2F%2Ft.test%3A80%2Fa",
        )
        .unwrap();
        assert_eq!(magnet.info_hash.len(), 40);
        assert_eq!(magnet.name.as_deref(), Some("[G] Show - 05"));
        assert_eq!(magnet.size_bytes, Some(42));
        assert_eq!(magnet.trackers, ["udp://t.test:80/a"]);
    }

    #[test]
    fn base32_and_hex_agree() {
        // All ones and all zeroes have an obvious spelling in both.
        assert_eq!(hex_hash(&"7".repeat(32)), Some("f".repeat(40)));
        assert_eq!(hex_hash(&"A".repeat(32)), Some("0".repeat(40)));
        assert_eq!(
            hex_hash("MFRGGZDFMZTWQ2LKNNWG23TPOBYXE43U"),
            Some("6162636465666768696a6b6c6d6e6f7071727374".into())
        );
        assert_eq!(hex_hash("nope"), None);
    }

    #[test]
    fn a_broken_escape_is_left_alone() {
        assert_eq!(percent_decode("50%é% %41"), "50%é% A");
    }

    #[test]
    fn takes_only_an_episode_off_a_query() {
        assert_eq!(without_episode("Show S01E05").as_deref(), Some("Show"));
        assert_eq!(without_episode("Show - 05").as_deref(), Some("Show"));
        assert_eq!(without_episode("Show"), None);
        assert_eq!(without_episode("Show Season 2"), None);
    }
}
