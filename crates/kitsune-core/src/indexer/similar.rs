//! Pick the next episode's release that most closely resembles the one playing.
//!
//! The reader picked a release for episode N -- a fansub group, a resolution,
//! a source, a codec, an audio track, perhaps a subtitle or dual-audio tag.
//! When episode N+1 is not in the same torrent, the best automatic pick is the
//! release that keeps those traits rather than whichever release the ranker
//! happened to put first.
//!
//! This module is deliberately conservative. A candidate must agree on every
//! trait the reference states (group, resolution, source and any named codec,
//! audio or subtitle family), and its remaining tags must be close enough by
//! Jaccard similarity. When nothing meets that bar the caller gets `None` and
//! falls back to showing the normal release list instead of picking something
//! questionable.
//!
//! Pure: no network, no clock, no panics.

use std::collections::BTreeSet;

use crate::types::{ParsedRelease, Release, ReleaseSource, Resolution};

use super::normalize::normalize;
use super::parse::parse_release;
use super::quality::parse_quality;

/// Minimum Jaccard similarity between the reference's and candidate's extra
/// release tags (codec/audio/subtitle and other descriptors).
const MIN_TAG_SIMILARITY: f64 = 0.5;

/// Codec/bit-depth words that must not change between consecutive episodes.
const CODEC_TOKENS: &[&str] = &[
    "x264", "x265", "h264", "h265", "avc", "hevc", "av1", "vp9", "xvid", "divx", "10bit", "8bit",
    "hi10p", "hi10",
];

/// Audio codec/channel words that must not change between consecutive episodes.
const AUDIO_TOKENS: &[&str] = &[
    "aac", "flac", "opus", "mp3", "ac3", "eac3", "dts", "truehd", "pcm", "alac", "vorbis", "2ch",
    "6ch", "8ch", "stereo", "mono",
];

/// Subtitle/language words that must not disappear between consecutive
/// episodes. The group name itself is compared separately.
const SUBTITLE_TOKENS: &[&str] = &[
    "sub",
    "subs",
    "subtitle",
    "subtitles",
    "softsub",
    "hardsub",
    "multi",
    "dual",
    "dub",
    "dubbed",
    "eng",
    "jpn",
    "english",
    "japanese",
];

/// What the similarity pass needs to know about one name.
struct Fingerprint {
    group: Option<String>,
    resolution: Resolution,
    source: ReleaseSource,
    remux: bool,
    tags: BTreeSet<String>,
    parsed: ParsedRelease,
}

/// Best candidate for the next episode across different releases, or `None`
/// when no candidate is a reliable match.
///
/// `reference` may be the current release title or its file name (the caller
/// strips directory components and outer video extensions are handled here).
/// `candidates` is expected to be already filtered and ranked by the indexer
/// pipeline; ties keep that order. A release with zero seeders is never picked
/// because it is not actually available.
pub fn pick_similar_next<'a>(
    reference: &str,
    episode: u32,
    absolute_episode: Option<u32>,
    candidates: &'a [Release],
) -> Option<&'a Release> {
    if episode == 0 {
        return None;
    }

    let reference = fingerprint(reference);
    let mut best: Option<(usize, i64)> = None;

    for (index, release) in candidates.iter().enumerate() {
        if release.seeders == Some(0) {
            continue;
        }
        let candidate = fingerprint(&release.title);
        if !matches_episode(&candidate.parsed, episode, absolute_episode) {
            continue;
        }
        let Some(score) = match_score(&reference, &candidate) else {
            continue;
        };
        // Strictly greater keeps the earliest (best-ranked) candidate on ties.
        if best.map_or(true, |(_, best_score)| score > best_score) {
            best = Some((index, score));
        }
    }

    best.map(|(index, _)| &candidates[index])
}

/// Whether a candidate claims the episode we asked for, in either relative or
/// absolute numbering.
fn matches_episode(parsed: &ParsedRelease, episode: u32, absolute: Option<u32>) -> bool {
    let wanted = |number: u32| number == episode || absolute == Some(number);
    parsed.episode.map_or(false, wanted) || parsed.absolute_episode.map_or(false, wanted)
}

/// Score a candidate against the reference, or reject it when it differs on a
/// trait the reference declares.
fn match_score(reference: &Fingerprint, candidate: &Fingerprint) -> Option<i64> {
    // Group: when the reference names one, the next episode must come from the
    // same group. A candidate with no group cannot prove that.
    if let Some(reference_group) = &reference.group {
        match &candidate.group {
            Some(candidate_group) if candidate_group == reference_group => {}
            _ => return None,
        }
    }

    // Resolution and source are hard constraints when the reference states
    // them: dropping quality for the next episode is exactly what this feature
    // exists to avoid.
    if reference.resolution != Resolution::Unknown && candidate.resolution != reference.resolution {
        return None;
    }
    if reference.source != ReleaseSource::Unknown && candidate.source != reference.source {
        return None;
    }
    if reference.remux && !candidate.remux {
        return None;
    }

    // Codec/audio/subtitle families are preserved when the reference names
    // them. Every category the reference states must still be present on the
    // candidate: silence about subtitles is not proof the subtitles are there,
    // and a shared word like "multi" must not let "Multi-Audio" stand in for
    // "Multi-Subs".
    let reference_codec = category(&reference.tags, CODEC_TOKENS);
    let candidate_codec = category(&candidate.tags, CODEC_TOKENS);
    if !reference_codec.is_empty() && !reference_codec.is_subset(&candidate_codec) {
        return None;
    }

    let reference_audio = category(&reference.tags, AUDIO_TOKENS);
    let candidate_audio = category(&candidate.tags, AUDIO_TOKENS);
    if !reference_audio.is_empty() && !reference_audio.is_subset(&candidate_audio) {
        return None;
    }

    let reference_subtitles = category(&reference.tags, SUBTITLE_TOKENS);
    let candidate_subtitles = category(&candidate.tags, SUBTITLE_TOKENS);
    if !reference_subtitles.is_empty() && !reference_subtitles.is_subset(&candidate_subtitles) {
        return None;
    }

    // The reference needs at least one real signal to match on. A bare name
    // with no group, quality or tags cannot justify an automatic pick.
    let has_evidence = reference.group.is_some()
        || reference.resolution != Resolution::Unknown
        || reference.source != ReleaseSource::Unknown
        || !reference.tags.is_empty();
    if !has_evidence {
        return None;
    }

    let similarity = if reference.tags.is_empty() {
        // Nothing beyond group/quality/source was named (common for a pack
        // title or a plain file name), so those hard matches are the whole
        // signal. Keep a neutral score so seeding/ranking breaks ties.
        0.5
    } else {
        if candidate.tags.is_empty() {
            return None;
        }
        let common = reference.tags.intersection(&candidate.tags).count() as f64;
        let union = reference.tags.union(&candidate.tags).count() as f64;
        let similarity = common / union.max(1.0);
        if similarity < MIN_TAG_SIMILARITY {
            return None;
        }
        similarity
    };

    let mut score: i64 = 0;
    if reference.group.is_some() {
        score += 400;
    }
    if reference.resolution != Resolution::Unknown {
        score += 200;
    }
    if reference.source != ReleaseSource::Unknown {
        score += 120;
    }
    if reference.remux == candidate.remux {
        score += 20;
    }
    score += (similarity * 300.0).round() as i64;

    // Small bonuses for shared specific traits, so a candidate that names the
    // same codec/audio/subtitle wins over one that simply omits them.
    score += reference_codec.intersection(&candidate_codec).count() as i64 * 10;
    score += reference_audio.intersection(&candidate_audio).count() as i64 * 10;
    score += reference_subtitles
        .intersection(&candidate_subtitles)
        .count() as i64
        * 10;

    Some(score)
}

/// Extract the fingerprint of one release name or file name.
fn fingerprint(name: &str) -> Fingerprint {
    let clean = strip_video_extension(name.trim());
    let parsed = parse_release(clean);
    let quality = parse_quality(clean);
    let normalized = normalize(clean).to_lowercase();

    let mut ignored = BTreeSet::new();
    if let Some(group) = parsed.subgroup.as_deref() {
        ignored.extend(tokenize(group));
    }
    if let Some(title) = parsed.title.as_deref() {
        ignored.extend(tokenize(title));
    }

    let tags = tokenize(&normalized)
        .into_iter()
        .filter(|token| !ignored.contains(token))
        .filter(|token| !is_ignored_token(token))
        .collect();

    Fingerprint {
        group: parsed.subgroup.as_deref().map(group_key),
        resolution: quality.resolution,
        source: quality.source,
        remux: quality.remux,
        tags,
        parsed,
    }
}

/// Canonical form of a release group for comparison: case-folded and split
/// into tokens so `Erai-raws` and `Erai raws` agree.
fn group_key(group: &str) -> String {
    tokenize(&normalize(group).to_lowercase()).join(" ")
}

/// Tokens are lowercase alphanumeric runs; punctuation and brackets separate
/// them.
fn tokenize(input: &str) -> Vec<String> {
    input
        .split(|ch: char| !ch.is_alphanumeric())
        .filter(|token| !token.is_empty())
        .map(str::to_lowercase)
        .collect()
}

/// Drop a trailing video extension so `.mkv` and friends never become tags.
fn strip_video_extension(name: &str) -> &str {
    let lower = name.to_ascii_lowercase();
    for extension in [".mkv", ".mp4", ".avi", ".webm", ".mov", ".m4v"] {
        if lower.ends_with(extension) {
            return &name[..name.len() - extension.len()];
        }
    }
    name
}

/// Whether a token carries no release identity and would only add noise to the
/// tag comparison.
fn is_ignored_token(token: &str) -> bool {
    // Episode/season numbers, quality words that are compared structurally,
    // and release CRC/hash brackets.
    if token.bytes().all(|byte| byte.is_ascii_digit()) {
        return true;
    }
    if token.len() >= 6
        && token.bytes().all(|byte| byte.is_ascii_hexdigit())
        && token.bytes().any(|byte| byte.is_ascii_digit())
        && token.bytes().any(|byte| byte.is_ascii_alphabetic())
    {
        return true;
    }
    if is_episode_marker(token) || is_quality_word(token) {
        return true;
    }
    matches!(
        token,
        "ep" | "episode" | "season" | "batch" | "complete" | "cour" | "part"
    )
}

/// Whether a token is an episode/season/revision marker such as `s01e02`,
/// `1x02`, `e05`, `s02` or `v2`.
fn is_episode_marker(token: &str) -> bool {
    if let Some(rest) = token.strip_prefix('s') {
        if let Some((season, episode)) = rest.split_once('e') {
            return all_digits(season) && all_digits(episode);
        }
        return all_digits(rest);
    }
    if let Some(rest) = token.strip_prefix('e') {
        if all_digits(rest) {
            return true;
        }
    }
    if let Some((season, episode)) = token.split_once('x') {
        if all_digits(season) && all_digits(episode) {
            return true;
        }
    }
    if let Some(rest) = token.strip_prefix('v') {
        if all_digits(rest) {
            return true;
        }
    }
    false
}

fn all_digits(value: &str) -> bool {
    !value.is_empty() && value.bytes().all(|byte| byte.is_ascii_digit())
}

/// Quality words already compared through [`parse_quality`]. Dropping them
/// from the tag set keeps spelling variants (`WEB-DL` vs `WEBDL`) from looking
/// like a mismatch in the free-form tags.
fn is_quality_word(token: &str) -> bool {
    matches!(
        token,
        "360p"
            | "480p"
            | "540p"
            | "576p"
            | "720p"
            | "1080p"
            | "2160p"
            | "4k"
            | "web"
            | "dl"
            | "webdl"
            | "webrip"
            | "bluray"
            | "blu"
            | "ray"
            | "bdrip"
            | "brrip"
            | "bd"
            | "rip"
            | "hdtv"
            | "dvd"
            | "dvdrip"
            | "tvrip"
            | "sdtv"
            | "pdtv"
            | "dsr"
            | "remux"
            | "rawhd"
    )
}

/// The subset of `tags` that belongs to one vocabulary, with common spelling
/// variants folded together so `[Subs]` and `[Subtitle]` compare equal.
fn category(tags: &BTreeSet<String>, vocabulary: &[&str]) -> BTreeSet<String> {
    tags.iter()
        .filter(|token| vocabulary.contains(&token.as_str()))
        .map(|token| match token.as_str() {
            "subs" | "subtitle" | "subtitles" => "sub".to_string(),
            "eng" => "english".to_string(),
            "jpn" => "japanese".to_string(),
            "dubbed" => "dub".to_string(),
            _ => token.clone(),
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::ProviderId;

    fn release(title: &str, seeders: Option<u32>) -> Release {
        let quality = parse_quality(title);
        Release {
            title: title.to_string(),
            indexer: ProviderId::Nyaa,
            magnet_uri: "magnet:?xt=urn:btih:cab507494d02ebb1178b38f2e9d7be299c86b862".into(),
            torrent_url: None,
            info_hash: None,
            size_bytes: None,
            seeders,
            leechers: None,
            published_at: None,
            resolution: quality.resolution,
            source: quality.source,
            remux: quality.remux,
            trusted: false,
            parsed: parse_release(title),
            score: 0,
        }
    }

    #[test]
    fn picks_the_release_with_the_same_group_quality_codec_and_audio() {
        let reference = "[SubsPlease] Show - 01 (1080p) [WEB-DL] [x264] [AAC] [ABCD1234].mkv";
        let candidates = vec![
            release(
                "[SubsPlease] Show - 02 (1080p) [WEB-DL] [x265] [AAC]",
                Some(40),
            ),
            release(
                "[OtherGroup] Show - 02 (1080p) [WEB-DL] [x264] [AAC]",
                Some(40),
            ),
            release(
                "[SubsPlease] Show - 02 (720p) [WEB-DL] [x264] [AAC]",
                Some(40),
            ),
            release(
                "[SubsPlease] Show - 02 (1080p) [WEB-DL] [x264] [AAC] [EFGH5678]",
                Some(12),
            ),
        ];

        let picked = pick_similar_next(reference, 2, None, &candidates).expect("a match");
        assert_eq!(
            picked.title,
            "[SubsPlease] Show - 02 (1080p) [WEB-DL] [x264] [AAC] [EFGH5678]"
        );
    }

    #[test]
    fn rejects_a_different_codec_when_the_reference_names_one() {
        let reference = "[SubsPlease] Show - 01 (1080p) [x264] [AAC]";
        let candidates = vec![release(
            "[SubsPlease] Show - 02 (1080p) [x265] [AAC]",
            Some(20),
        )];

        assert!(pick_similar_next(reference, 2, None, &candidates).is_none());
    }

    #[test]
    fn rejects_a_different_audio_codec() {
        let reference = "[SubsPlease] Show - 01 (1080p) [x264] [AAC]";
        let candidates = vec![release(
            "[SubsPlease] Show - 02 (1080p) [x264] [FLAC]",
            Some(20),
        )];

        assert!(pick_similar_next(reference, 2, None, &candidates).is_none());
    }

    #[test]
    fn rejects_a_different_group() {
        let reference = "[SubsPlease] Show - 01 (1080p) [x264] [AAC]";
        let candidates = vec![release(
            "[Erai-raws] Show - 02 (1080p) [x264] [AAC]",
            Some(20),
        )];

        assert!(pick_similar_next(reference, 2, None, &candidates).is_none());
    }

    #[test]
    fn rejects_a_candidate_that_drops_the_reference_subtitles() {
        let reference = "[SubsPlease] Show - 01 (1080p) [Multi-Subs] [x264] [AAC]";
        let candidates = vec![release(
            "[SubsPlease] Show - 02 (1080p) [x264] [AAC]",
            Some(20),
        )];

        assert!(pick_similar_next(reference, 2, None, &candidates).is_none());
    }

    #[test]
    fn rejects_a_shared_word_from_a_different_subtitle_category() {
        let reference = "[SubsPlease] Show - 01 (1080p) [Multi-Subs] [x264] [AAC]";
        let candidates = vec![release(
            "[SubsPlease] Show - 02 (1080p) [Multi-Audio] [x264] [AAC]",
            Some(20),
        )];

        assert!(pick_similar_next(reference, 2, None, &candidates).is_none());
    }

    #[test]
    fn accepts_singular_and_plural_subtitle_spellings() {
        let reference = "[SubsPlease] Show - 01 (1080p) [Multi-Subs] [x264] [AAC]";
        let candidates = vec![release(
            "[SubsPlease] Show - 02 (1080p) [Multi-Sub] [x264] [AAC]",
            Some(20),
        )];

        assert!(pick_similar_next(reference, 2, None, &candidates).is_some());
    }

    #[test]
    fn rejects_a_candidate_that_drops_a_declared_codec_detail() {
        let reference = "[Group] Show - 01 (1080p) [x264] [10bit] [AAC]";
        let candidates = vec![release(
            "[Group] Show - 02 (1080p) [x264] [8bit] [AAC]",
            Some(20),
        )];

        assert!(pick_similar_next(reference, 2, None, &candidates).is_none());
    }

    #[test]
    fn accepts_season_and_episode_spellings_and_file_extensions() {
        let reference = "[Group] Show S01E01 1080p WEB-DL x264 AAC.mkv";
        let candidates = vec![release(
            "[Group] Show S01E02 1080p WEB-DL x264 AAC [ABCDEF12]",
            Some(8),
        )];

        let picked = pick_similar_next(reference, 2, Some(2), &candidates).expect("a match");
        assert!(picked.title.contains("S01E02"));
    }

    #[test]
    fn matches_an_absolute_episode_spelling() {
        let reference = "[Group] Show S02E01 1080p WEB-DL x264 AAC";
        let candidates = vec![release("[Group] Show - 14 1080p WEB-DL x264 AAC", Some(8))];

        let picked = pick_similar_next(reference, 2, Some(14), &candidates).expect("a match");
        assert!(picked.title.contains("14"));
    }

    #[test]
    fn ignores_a_candidate_for_the_wrong_episode() {
        let reference = "[Group] Show - 01 (1080p) [x264] [AAC]";
        let candidates = vec![release("[Group] Show - 03 (1080p) [x264] [AAC]", Some(20))];

        assert!(pick_similar_next(reference, 2, None, &candidates).is_none());
    }

    #[test]
    fn rejects_a_dead_release() {
        let reference = "[Group] Show - 01 (1080p) [x264] [AAC]";
        let candidates = vec![release("[Group] Show - 02 (1080p) [x264] [AAC]", Some(0))];

        assert!(pick_similar_next(reference, 2, None, &candidates).is_none());
    }

    #[test]
    fn returns_none_when_nothing_is_close_enough() {
        let reference = "[Group] Show - 01 (1080p) [BluRay] [x264] [FLAC]";
        let candidates = vec![
            release("[Other] Show - 02 (720p) [WEB-DL] [x265] [AAC]", Some(50)),
            release("[Group] Show - 02 (1080p) [WEB-Rip] [x265] [AAC]", Some(50)),
        ];

        assert!(pick_similar_next(reference, 2, None, &candidates).is_none());
    }

    #[test]
    fn a_plain_pack_reference_can_match_on_group_and_quality() {
        let reference = "[Group] Show Season 1 (1080p) [WEB-DL] (Batch)";
        let candidates = vec![
            release("[Other] Show - 02 (1080p) [WEB-DL]", Some(50)),
            release("[Group] Show - 02 (1080p) [WEB-DL]", Some(10)),
        ];

        let picked = pick_similar_next(reference, 2, None, &candidates).expect("a match");
        assert_eq!(picked.title, "[Group] Show - 02 (1080p) [WEB-DL]");
    }

    #[test]
    fn ties_keep_the_already_ranked_order() {
        let reference = "[Group] Show - 01 (1080p) [x264] [AAC]";
        let candidates = vec![
            release("[Group] Show - 02 (1080p) [x264] [AAC]", Some(40)),
            release("[Group] Show - 02 (1080p) [x264] [AAC]", Some(10)),
        ];

        let picked = pick_similar_next(reference, 2, None, &candidates).expect("a match");
        assert_eq!(picked.seeders, Some(40));
    }
}
