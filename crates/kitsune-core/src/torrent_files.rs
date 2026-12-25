//! Matching a torrent's files against an episode number.
//!
//! Ported from the Svelte frontend's `src/lib/torrent-files.ts`, so both
//! frontends agree on which file an episode is.
//!
//! A torrent ships more than the episode: subtitles, cover art, sample clips
//! and sometimes a whole batch. The reader selects an episode and expects the
//! right video, so this is the rule that turns "episode 7" into one file -- or
//! into nothing, when the naming genuinely does not line up and the reader must
//! pick by hand.

use std::cmp::Ordering;

use fancy_regex::Regex;
use once_cell::sync::Lazy;
use serde::{Deserialize, Serialize};

use crate::player::state::TorrentFile;

/// What a file is, for the type icon and label in a file row.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum FileKind {
    Video,
    Subtitle,
    Image,
    Other,
}

/// Whether a file's name carries `number` as a delimited token.
///
/// The number is matched as a delimited token so "03" does not match "1080p" or
/// "2023". Split out so the relative and absolute spellings share one rule.
pub fn match_number(files: &[TorrentFile], number: u32) -> Option<&TorrentFile> {
    // `0*` lets the same pattern match a zero-padded number, so "03" and "3"
    // both resolve. `(?:^|[^0-9]) ... (?:[^0-9]|$)` is the token boundary.
    let pattern = Regex::new(&format!(r"(?:^|[^0-9])0*{number}(?:[^0-9]|$)")).ok()?;

    let direct = files
        .iter()
        .find(|file| pattern.is_match(&file.name).unwrap_or(false));
    if direct.is_some() {
        return direct;
    }

    // Fall back to the zero-padded spelling before giving up, since some
    // releases only ever write "03" and a bare "3" would not match.
    let token = format!("{number:02}");
    files.iter().find(|file| file.name.contains(&token))
}

/// The file that best matches an episode number, or `None` when nothing does.
///
/// `offset` bridges a later cour's numbering: its releases are named with the
/// running total (`Show - 13`) even though its own list starts at 1. It is 0 for
/// an ordinary 1..N season, in which case the absolute attempt would repeat the
/// relative one and is skipped.
pub fn file_for_episode(files: &[TorrentFile], number: u32, offset: u32) -> Option<&TorrentFile> {
    let direct = match_number(files, number);
    if direct.is_some() {
        return direct;
    }

    let absolute = number + offset;
    if absolute == number {
        return None;
    }

    match_number(files, absolute)
}

/// Whether a file looks like something a video player can open.
pub fn is_playable(name: &str) -> bool {
    static PLAYABLE: Lazy<Regex> =
        Lazy::new(|| Regex::new(r"(?i)\.(mkv|mp4|avi|webm|mov|m4v)$").unwrap());
    PLAYABLE.is_match(name).unwrap_or(false)
}

/// Parse a `.torrent` file's metadata into its file rows without an engine.
///
/// Uses the same file ordering librqbit exposes as file indices: multi-file
/// torrents follow `info.files`, and a single-file torrent is index 0. Paths
/// are joined the way librqbit's relative filenames are. `None` means the
/// bytes are not a usable torrent; callers fall back to the normal search.
pub fn files_from_torrent_bytes(bytes: &[u8]) -> Option<Vec<TorrentFile>> {
    use crate::indexer::probe::{parse_bencode, Bencode};

    let root = parse_bencode(bytes).ok()?;
    let info = root.get(b"info")?;

    if let Some(Bencode::List(items)) = info.get(b"files") {
        if items.is_empty() {
            return None;
        }
        let mut files = Vec::with_capacity(items.len());
        for (idx, entry) in items.iter().enumerate() {
            let Some(Bencode::List(parts)) = entry.get(b"path") else {
                return None;
            };
            let mut components = Vec::with_capacity(parts.len());
            for part in parts {
                let bytes = part.as_bytes()?;
                components.push(String::from_utf8_lossy(bytes).into_owned());
            }
            if components.is_empty() {
                return None;
            }
            let length = entry.get(b"length")?.as_int()?;
            let length_bytes = u64::try_from(length).ok()?;
            files.push(TorrentFile {
                idx,
                name: components.join("/"),
                length_bytes,
            });
        }
        return Some(files);
    }

    let name = info.get(b"name")?.as_bytes()?;
    let name = String::from_utf8_lossy(name).into_owned();
    let length = info.get(b"length")?.as_int()?;
    let length_bytes = u64::try_from(length).ok()?;
    if name.is_empty() {
        return None;
    }
    Some(vec![TorrentFile {
        idx: 0,
        name,
        length_bytes,
    }])
}

/// The episode number a file name announces, if any.
///
/// A season pack lists `Show - 01.mkv`, `Show - 02.mkv`, ... and playback must
/// know which episode each file is so selecting one saves the right Continue
/// point and the player can move to the next. The extension is stripped first:
/// the release parser treats dots as separators, so leaving `.mkv` attached
/// would turn `Show 05.mkv` into `Show 05 mkv` and hide a bare trailing 05.
/// A file named only by its number (`05.mkv` inside a season folder) is also
/// accepted. Delegates to the indexer's parser so a file name is read exactly
/// like a release name, with the same delimited-token discipline that stops
/// `1080p` matching as episode 1080.
pub fn episode_from_name(name: &str) -> Option<u32> {
    // A torrent's file rows can carry a folder prefix (`Show/Show - 05.mkv`);
    // only the file's own name says which episode it is.
    let base = name.rsplit(['/', '\\']).next().unwrap_or(name).trim();
    if base.is_empty() {
        return None;
    }

    // Drop the last extension (`Show.S01E05.mkv` -> `Show.S01E05`). Keep the
    // rest of the dots intact; parse_release normalises them itself.
    let stem = match base.rfind('.') {
        Some(at) if at > 0 => &base[..at],
        _ => base,
    };

    let trimmed = stem.trim();
    if trimmed.is_empty() {
        return None;
    }

    // A bare numeric name is the episode in a season-pack folder.
    if trimmed.chars().all(|ch| ch.is_ascii_digit()) {
        if let Ok(number) = trimmed.parse::<u32>() {
            if (1..=9999).contains(&number) {
                return Some(number);
            }
        }
    }

    let parsed = crate::indexer::parse::parse_release(trimmed);
    parsed.episode.or(parsed.absolute_episode)
}

/// Whether `a` sorts before `b` when digit runs compare numerically.
///
/// Natural ordering keeps `Show - 2.mkv` ahead of `Show - 10.mkv` when the
/// episode number could not be parsed, and breaks ties between two files that
/// claim the same episode (dual-audio, different subs) deterministically.
fn natural_cmp(a: &str, b: &str) -> Ordering {
    let a = a.to_lowercase();
    let b = b.to_lowercase();
    let mut ai = a.char_indices().peekable();
    let mut bi = b.char_indices().peekable();

    loop {
        match (ai.peek(), bi.peek()) {
            (None, None) => return Ordering::Equal,
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(&(a_start, ac)), Some(&(b_start, bc))) => {
                if ac.is_ascii_digit() && bc.is_ascii_digit() {
                    let a_digits = take_digits(&a, a_start);
                    let b_digits = take_digits(&b, b_start);
                    // Compare numeric values without overflowing on huge runs:
                    // strip leading zeroes, then compare length first.
                    let a_num = a_digits.trim_start_matches('0');
                    let b_num = b_digits.trim_start_matches('0');
                    let ord = a_num
                        .len()
                        .cmp(&b_num.len())
                        .then_with(|| a_num.cmp(b_num))
                        .then_with(|| a_digits.len().cmp(&b_digits.len()));
                    if ord != Ordering::Equal {
                        return ord;
                    }
                    advance_chars(&mut ai, a_digits.chars().count());
                    advance_chars(&mut bi, b_digits.chars().count());
                } else {
                    if ac != bc {
                        return ac.cmp(&bc);
                    }
                    ai.next();
                    bi.next();
                }
            }
        }
    }
}

fn take_digits(text: &str, start: usize) -> &str {
    let rest = &text[start..];
    let end = rest
        .find(|ch: char| !ch.is_ascii_digit())
        .unwrap_or(rest.len());
    &rest[..end]
}

fn advance_chars<I: Iterator>(iter: &mut std::iter::Peekable<I>, count: usize) {
    for _ in 0..count {
        iter.next();
    }
}

/// Every playable video in episode order.
///
/// Non-video files (subtitles, images, samples' posters, ...) are left out so
/// "next episode" never walks onto an `.srt`. Known episode numbers sort first
/// and ascending; files whose names carry no number fall to the end in natural
/// filename order.
pub fn ordered_playable_files(files: &[TorrentFile]) -> Vec<&TorrentFile> {
    let mut rows: Vec<&TorrentFile> = files
        .iter()
        .filter(|file| is_playable(&file.name))
        .collect();

    rows.sort_by(
        |a, b| match (episode_from_name(&a.name), episode_from_name(&b.name)) {
            (Some(left), Some(right)) if left != right => left.cmp(&right),
            (Some(_), None) => Ordering::Less,
            (None, Some(_)) => Ordering::Greater,
            _ => natural_cmp(&a.name, &b.name).then_with(|| a.idx.cmp(&b.idx)),
        },
    );
    rows
}

/// The next episode after `current_idx` in episode order.
///
/// `None` when the current file is unknown or is the last episode, which is
/// what keeps the last episode of a pack from looping or advancing into an
/// unnumbered extra (an NCED, a preview) that sorted after the episodes.
/// Duplicate files for the same episode are skipped. An unnumbered current
/// file falls back to plain natural order.
pub fn next_playable_file<'a>(
    files: &'a [TorrentFile],
    current_idx: usize,
) -> Option<&'a TorrentFile> {
    let ordered = ordered_playable_files(files);
    let position = ordered.iter().position(|file| file.idx == current_idx)?;
    let current_episode = episode_from_name(&ordered[position].name);
    for candidate in &ordered[position + 1..] {
        match (current_episode, episode_from_name(&candidate.name)) {
            (Some(current), Some(next)) if next <= current => continue,
            (Some(_), None) => return None,
            _ => return Some(candidate),
        }
    }
    None
}

/// The previous episode before `current_idx` in episode order, the mirror of
/// [`next_playable_file`].
pub fn previous_playable_file<'a>(
    files: &'a [TorrentFile],
    current_idx: usize,
) -> Option<&'a TorrentFile> {
    let ordered = ordered_playable_files(files);
    let position = ordered.iter().position(|file| file.idx == current_idx)?;
    let current_episode = episode_from_name(&ordered[position].name);
    for candidate in ordered[..position].iter().rev() {
        match (current_episode, episode_from_name(&candidate.name)) {
            (Some(current), Some(previous)) if previous >= current => continue,
            (Some(_), None) => continue,
            _ => return Some(candidate),
        }
    }
    None
}

/// How many playable videos a torrent holds.
///
/// Deliberately counts only playable files: a release that ships the episode
/// beside a subtitle and cover art is one video, not three.
pub fn playable_count(files: &[TorrentFile]) -> usize {
    files.iter().filter(|file| is_playable(&file.name)).count()
}

/// The largest playable file, since a full-length episode dwarfs the sample
/// clips and cover art some releases ship beside it.
///
/// Falls back to the largest file of any kind, so a torrent whose naming is
/// opaque still plays something rather than nothing.
pub fn best_effort_file(files: &[TorrentFile]) -> Option<&TorrentFile> {
    let playable: Vec<&TorrentFile> = files
        .iter()
        .filter(|file| is_playable(&file.name))
        .collect();

    let pool = if playable.is_empty() {
        files.iter().collect::<Vec<_>>()
    } else {
        playable
    };

    pool.into_iter().max_by_key(|file| file.length_bytes)
}

/// The file to start automatically, or `None` to wait for the reader's pick.
///
/// The rule that keeps a batch from downloading an arbitrary guess: whenever
/// there is more than one video to choose from, NOTHING is started -- the reader
/// picks, and the torrent is held paused until they do. A single video always
/// starts, since there is no choice to make.
pub fn first_target_file(files: &[TorrentFile]) -> Option<&TorrentFile> {
    if playable_count(files) > 1 {
        return None;
    }
    best_effort_file(files)
}

/// Whether a file's name contains `query`, case-insensitively.
///
/// The file list's filter box. A plain substring match rather than a token
/// search: the reader is usually typing a fragment of a name. An empty query
/// matches everything.
pub fn matches_file_query(file: &TorrentFile, query: &str) -> bool {
    let needle = query.trim().to_lowercase();
    if needle.is_empty() {
        return true;
    }
    file.name.to_lowercase().contains(&needle)
}

/// Classify a file by its extension, for the row's icon and label.
pub fn file_kind(name: &str) -> FileKind {
    let lower = name.to_lowercase();
    if Regex::new(r"\.(mkv|mp4|avi|webm|mov|m4v|ts|m2ts)$")
        .map(|re| re.is_match(&lower).unwrap_or(false))
        .unwrap_or(false)
    {
        return FileKind::Video;
    }
    if Regex::new(r"\.(ass|srt|ssa|vtt|sub)$")
        .map(|re| re.is_match(&lower).unwrap_or(false))
        .unwrap_or(false)
    {
        return FileKind::Subtitle;
    }
    if Regex::new(r"\.(jpg|jpeg|png|gif|webp|bmp)$")
        .map(|re| re.is_match(&lower).unwrap_or(false))
        .unwrap_or(false)
    {
        return FileKind::Image;
    }
    FileKind::Other
}

#[cfg(test)]
mod tests {
    use super::*;

    fn file(idx: usize, name: &str, length_bytes: u64) -> TorrentFile {
        TorrentFile {
            idx,
            name: name.to_string(),
            length_bytes,
        }
    }

    #[test]
    fn matches_a_zero_padded_number() {
        let files = vec![file(0, "Show - 03 [1080p].mkv", 100)];
        assert!(match_number(&files, 3).is_some());
    }

    #[test]
    fn matches_the_right_episode_among_several() {
        let files = vec![
            file(0, "Show - 05 [1080p].mkv", 100),
            file(1, "Show - 06 [1080p].mkv", 100),
        ];
        assert_eq!(match_number(&files, 6).map(|f| f.idx), Some(1));
    }

    #[test]
    fn a_number_absent_from_the_name_does_not_match() {
        let files = vec![file(0, "Show - 05 [1080p].mkv", 100)];
        // 99 appears nowhere, not even as a substring.
        assert!(match_number(&files, 99).is_none());
    }

    #[test]
    fn file_for_episode_uses_the_offset() {
        let files = vec![file(0, "Show - 13.mkv", 100)];
        assert!(file_for_episode(&files, 1, 12).is_some());
        assert!(file_for_episode(&files, 1, 0).is_none());
    }

    #[test]
    fn a_batch_waits_for_a_pick() {
        let files = vec![file(0, "Show - 01.mkv", 100), file(1, "Show - 02.mkv", 100)];
        assert!(first_target_file(&files).is_none());
    }

    #[test]
    fn a_single_video_starts_automatically() {
        let files = vec![file(0, "Show - 01.mkv", 100), file(1, "Show - 01.srt", 1)];
        assert_eq!(first_target_file(&files).map(|f| f.idx), Some(0));
    }

    #[test]
    fn best_effort_prefers_the_largest_video() {
        let files = vec![
            file(0, "sample.mkv", 10),
            file(1, "episode.mkv", 900),
            file(2, "cover.jpg", 500),
        ];
        assert_eq!(best_effort_file(&files).map(|f| f.idx), Some(1));
    }

    #[test]
    fn query_matches_case_insensitively() {
        let f = file(0, "Show - 01 [SubsPlease].mkv", 100);
        assert!(matches_file_query(&f, "subsplease"));
        assert!(matches_file_query(&f, ""));
        assert!(!matches_file_query(&f, "nope"));
    }

    #[test]
    fn kind_is_classified_by_extension() {
        assert_eq!(file_kind("a.mkv"), FileKind::Video);
        assert_eq!(file_kind("a.srt"), FileKind::Subtitle);
        assert_eq!(file_kind("a.jpg"), FileKind::Image);
        assert_eq!(file_kind("a.txt"), FileKind::Other);
    }

    #[test]
    fn episode_from_name_reads_pack_file_names() {
        assert_eq!(episode_from_name("Show - 05.mkv"), Some(5));
        assert_eq!(episode_from_name("Show S01E06 [1080p].mkv"), Some(6));
        assert_eq!(episode_from_name("[Group] Show 07.mp4"), Some(7));
        assert_eq!(episode_from_name("Season 2/Show - 12.mkv"), Some(12));
        assert_eq!(episode_from_name("08.mkv"), Some(8));
        assert_eq!(episode_from_name("Show 1080p.mkv"), None);
        assert_eq!(episode_from_name("Show NCED.mkv"), None);
        assert_eq!(episode_from_name("Show - 05.srt"), Some(5));
    }

    #[test]
    fn playable_files_are_ordered_by_episode_and_skip_extras() {
        let files = vec![
            file(0, "Show - 10.mkv", 100),
            file(1, "Show - 02.mkv", 100),
            file(2, "Show - 02.srt", 1),
            file(3, "Show NCED.mkv", 50),
            file(4, "Show - 03.mkv", 100),
        ];
        let ordered: Vec<usize> = ordered_playable_files(&files)
            .into_iter()
            .map(|f| f.idx)
            .collect();
        assert_eq!(ordered, vec![1, 4, 0, 3]);
    }

    #[test]
    fn next_playable_file_follows_episode_order() {
        let files = vec![
            file(0, "Show - 10.mkv", 100),
            file(1, "Show - 02.mkv", 100),
            file(2, "Show - 03.mkv", 100),
            file(3, "Show - 02.srt", 1),
            file(4, "Show NCED.mkv", 50),
        ];
        assert_eq!(next_playable_file(&files, 1).map(|f| f.idx), Some(2));
        assert_eq!(next_playable_file(&files, 2).map(|f| f.idx), Some(0));
        // Last numbered episode stops instead of rolling into the NCED extra.
        assert_eq!(next_playable_file(&files, 0), None);
        assert_eq!(next_playable_file(&files, 3), None);
        assert_eq!(previous_playable_file(&files, 0).map(|f| f.idx), Some(2));
        assert_eq!(previous_playable_file(&files, 2).map(|f| f.idx), Some(1));
        assert_eq!(previous_playable_file(&files, 1), None);
        // An unnumbered extra chains by natural order.
        assert_eq!(previous_playable_file(&files, 4).map(|f| f.idx), Some(0));
        assert_eq!(next_playable_file(&files, 4), None);
    }

    fn bencode_string(value: &str) -> String {
        format!("{}:{}", value.len(), value)
    }

    fn torrent_file_entry(length: u64, path: &[&str]) -> String {
        let path = path
            .iter()
            .map(|part| bencode_string(part))
            .collect::<String>();
        format!("d6:lengthi{length}e4:pathl{path}ee")
    }

    #[test]
    fn parses_single_file_torrent_metadata() {
        let bytes = format!(
            "d4:infod6:lengthi123e4:name{}ee",
            bencode_string("Show - 01.mkv")
        );
        let files = files_from_torrent_bytes(bytes.as_bytes()).expect("parsed");
        assert_eq!(files, vec![file(0, "Show - 01.mkv", 123)]);
    }

    #[test]
    fn parses_multi_file_torrent_metadata_in_file_index_order() {
        let entries = format!(
            "{}{}",
            torrent_file_entry(100, &["Season 1", "Show - 01.mkv"]),
            torrent_file_entry(200, &["Season 1", "Show - 02.mkv"])
        );
        let bytes = format!("d4:infod5:filesl{entries}e4:name4:Showee");
        let files = files_from_torrent_bytes(bytes.as_bytes()).expect("parsed");
        assert_eq!(
            files,
            vec![
                file(0, "Season 1/Show - 01.mkv", 100),
                file(1, "Season 1/Show - 02.mkv", 200),
            ]
        );
    }

    #[test]
    fn malformed_torrent_metadata_is_rejected() {
        assert!(files_from_torrent_bytes(b"not a torrent").is_none());
        assert!(files_from_torrent_bytes(b"d4:infod4:name4:Show5:filesleee").is_none());
    }

    #[test]
    fn natural_order_handles_unparsed_names() {
        let files = vec![
            file(0, "Extra 10.mkv", 100),
            file(1, "Extra 2.mkv", 100),
            file(2, "Extra 1.mkv", 100),
        ];
        let ordered: Vec<usize> = ordered_playable_files(&files)
            .into_iter()
            .map(|f| f.idx)
            .collect();
        // Unnumbered extras sort after numbered files (none here) and
        // compare 1 < 2 < 10 naturally.
        assert_eq!(ordered, vec![2, 1, 0]);
    }
}
