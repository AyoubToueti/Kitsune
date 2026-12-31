//! Torrent indexers and the pipeline that turns a search into a ranked list.
//!
//! The work splits cleanly in two:
//!
//! * Pure parsing and ranking ([`normalize`], [`parse`], [`quality`],
//!   [`match_spec`], [`rank`]) -- ported from Sonarr, fully unit tested.
//! * A thin transport per indexer ([`nyaa`]) -- fetching a feed and mapping it
//!   into [`crate::types::Release`].
//!
//! [`search`] is the seam between them: it fetches, drops the releases that are
//! not the requested episode, and orders what is left. It is a free function
//! over `&dyn Indexer` so it can be tested against a stub without any network.

pub mod cache;
pub mod download;
pub mod manage;
pub mod match_spec;
pub mod normalize;
pub mod nyaa;
pub mod parse;
pub mod probe;
pub mod probe_rank;
pub mod quality;
pub mod query;
pub mod rank;
pub mod similar;
pub mod traits;
pub mod update;
pub mod wasm;

pub use cache::ReleaseCache;
pub use download::{download_to, DownloadError};
pub use manage::ExtensionInfo;
pub use match_spec::{EpisodeRequest, MatchRejection};
pub use nyaa::{NyaaIndexer, NYAA_ENDPOINT};
pub use probe::{probe_releases_on_own_session, probe_releases_standalone};
pub use probe_rank::{
    combined_score, health_badge, outcome, probe_score, HealthBadge, ProbeOutcome,
};
pub use query::SearchMode;
pub use similar::pick_similar_next;
pub use traits::{Indexer, IndexerError};
pub use wasm::WasmIndexer;

use std::path::{Path, PathBuf};
use std::sync::{Arc, PoisonError, RwLock};

use kitsune_ext_api::IndexEntry;

use crate::types::{Release, ReleasePreference};

/// What to search for, assembled from an [`crate::types::Anime`] by the UI.
///
/// Titles and episode travel together because an anime search is always "this
/// work, this episode"; splitting them would let a caller search for a title
/// with no episode and silently get a season pack back.
///
/// There are several titles, not one, because a work has an English title and a
/// romaji one and either may be what an uploader used. They are searched in the
/// order given, best first.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReleaseRequest {
    /// The work's title forms, best first, as the indexers should search them.
    pub titles: Vec<String>,
    /// The episode to find, or `None` for a film or a title-level search.
    pub episode: Option<u32>,
    /// The work-wide episode number, when it differs from `episode`.
    ///
    /// A later cour's list restarts at 1 while its releases carry the running
    /// total, so both spellings are worth matching. `None` means the two agree
    /// and only `episode` is in play.
    pub absolute_episode: Option<u32>,
    /// Whether to find the one episode or the packs that contain it.
    pub mode: SearchMode,
}

impl ReleaseRequest {
    /// The query strings to send to an indexer, most promising first.
    ///
    /// A single query cannot find a release reliably: a colon in a title breaks
    /// Nyaa's term matching, releases spell an episode `S03E09` rather than
    /// `09`, and a release may name the work by either its English or its romaji
    /// title. The construction lives in [`query`] so it can be tested on its own.
    pub fn queries(&self) -> Vec<String> {
        query::build_queries_in_mode(&self.titles, self.episode, self.mode, query::MAX_QUERIES)
    }

    /// The matcher's view of this request.
    ///
    /// The season comes from the title, defaulting to 1 once an episode is in
    /// play: a season-1 entry is titled without a marker, but its releases are
    /// still named `S01E01`. Without the default, a season-2 release carrying
    /// the same episode number would satisfy a season-1 search.
    ///
    /// A pack search returns `None`: filtering for packs is `is_pack`, not an
    /// episode match, and [`refine`] handles that case directly.
    pub fn as_match(&self) -> Option<EpisodeRequest> {
        if self.mode == SearchMode::Packs {
            return None;
        }

        // Any title form may state the season: the preferred one is often the
        // romaji without a marker while the English form says `Season 4`.
        let season = query::stated_season(&self.titles).unwrap_or(1);
        self.episode.map(|episode| match self.absolute_episode {
            Some(absolute) => {
                EpisodeRequest::anime_in_season_with_absolute(episode, absolute, season)
            }
            None => EpisodeRequest::anime_in_season(episode, season),
        })
    }
}

/// Run a search end to end: fetch, filter to the episode, rank best-first.
///
/// Filtering happens before ranking so the ranker only ever orders releases
/// that are actually the right episode. When the request names no episode the
/// filter is skipped, which is what makes a film or a batch search possible.
pub async fn search(
    indexer: &dyn Indexer,
    request: &ReleaseRequest,
    preference: &ReleasePreference,
) -> Result<Vec<Release>, IndexerError> {
    // The queries are run one at a time rather than concurrently. Nyaa is a
    // scraped mirror, and a burst of simultaneous requests is the quickest
    // way to be throttled -- the wrong trade for a search a viewer is
    // waiting on. Results are merged and de-duplicated before ranking, since
    // the variants deliberately overlap.
    let mut found: Vec<Release> = Vec::new();
    for query in request.queries() {
        let mut batch = indexer.search(&query).await?;
        found.append(&mut batch);
    }

    dedupe(&mut found);
    Ok(refine(found, request, preference))
}

/// Drop releases that name the same torrent more than once.
///
/// The query fan-out means the same release is routinely returned for
/// several spellings, so the merge would otherwise show it repeatedly. The
/// info hash is the real identity when the indexer gave one; otherwise the
/// release name is compared with its spelling differences collapsed, so
/// `Show_01` and `Show.01` are recognised as the same upload.
///
/// Run before ranking: de-duplication is a set operation and the ranker's
/// output is an order, so doing it afterwards would mean sorting entries
/// that are about to be thrown away.
pub fn dedupe(releases: &mut Vec<Release>) {
    let mut seen: std::collections::HashMap<String, usize> = Default::default();
    let mut kept: Vec<Release> = Vec::with_capacity(releases.len());
    for release in releases.drain(..) {
        let key = match release.info_hash.as_deref() {
            Some(hash) if !hash.trim().is_empty() => format!("hash:{}", hash.trim().to_lowercase()),
            _ => format!(
                "title:{}",
                normalize::normalize(&release.title).to_lowercase()
            ),
        };
        match seen.get(&key) {
            // The first copy wins, but remembers who else listed it.
            Some(&at) => {
                for source in release.sources {
                    if !kept[at].sources.contains(&source) {
                        kept[at].sources.push(source);
                    }
                }
            }
            None => {
                seen.insert(key, kept.len());
                kept.push(release);
            }
        }
    }
    *releases = kept;
}

/// Filter and rank an already-fetched set of releases.
///
/// Split from [`search`] so the pipeline can be tested on fixtures with no
/// indexer at all.
pub fn refine(
    releases: Vec<Release>,
    request: &ReleaseRequest,
    preference: &ReleasePreference,
) -> Vec<Release> {
    let mut kept = match (request.mode, request.as_match()) {
        // A pack search keeps only the releases that ARE packs. Without this
        // branch `as_match` returning `None` would leave the list unfiltered,
        // handing back every single-episode release too.
        (SearchMode::Packs, _) => releases
            .into_iter()
            .filter(|release| parse::is_pack(&release.title))
            .collect(),
        (_, Some(matcher)) => releases
            .into_iter()
            .filter(|release| match_spec::matches(release, &matcher).is_ok())
            .collect(),
        // A film or whole-work search names no episode, so there is nothing to
        // filter against: the title match is the whole answer.
        (_, None) => releases,
    };

    // A search that filtered everything out is a legitimate empty result; the
    // UI shows "no releases found" rather than falling back to the unfiltered
    // list, which would hand the viewer the wrong episode.
    rank::rank(&mut kept, preference);
    kept
}

/// The set of indexers a search fans out to.
///
/// A `Vec<Arc<dyn Indexer>>` rather than one indexer, so adding a second source
/// is a change in one place. Held behind an `Arc` so a caller can clone it and
/// search without holding a lock across the await.
///
/// Lives here rather than in a frontend so both the Tauri and Qt apps search
/// the same indexer set with the same fan-out.
pub struct IndexerRegistry {
    /// Behind a lock so extensions can change while the app is running.
    indexers: RwLock<Vec<Arc<dyn Indexer>>>,
    /// Empty for a registry built from an explicit set.
    dir: PathBuf,
    /// Extension folders that failed to load, and why.
    errors: RwLock<Vec<(PathBuf, String)>>,
    /// The last index fetched.
    catalog: RwLock<Vec<IndexEntry>>,
    /// One change to the folder at a time.
    changes: tokio::sync::Mutex<()>,
}

/// Where extensions are installed.
pub fn extensions_dir() -> PathBuf {
    dirs::data_dir()
        .unwrap_or_else(std::env::temp_dir)
        .join("kitsune")
        .join("extensions")
}

type Loaded = (Vec<Arc<dyn Indexer>>, Vec<(PathBuf, String)>);

/// The enabled sources in `dir`, plus the failures. A working extension named
/// `nyaa` replaces the built-in.
fn load_indexers(dir: &Path) -> Loaded {
    let state = manage::State::read(dir);
    let mut indexers: Vec<Arc<dyn Indexer>> = Vec::new();
    let mut errors = Vec::new();
    for folder in manage::folders(dir) {
        if state.disabled.contains(&folder.id()) {
            continue;
        }
        let error = match WasmIndexer::load(&folder.path) {
            Ok(extension) if indexers.iter().any(|i| i.name() == extension.name()) => {
                "another folder already provides this id".to_string()
            }
            Ok(extension) => {
                indexers.push(Arc::new(extension));
                continue;
            }
            Err(error) => error,
        };
        tracing::warn!("skipping extension {}: {error}", folder.path.display());
        errors.push((folder.path, error));
    }
    if !state.disabled.contains(manage::BUILT_IN)
        && !indexers.iter().any(|i| i.name() == manage::BUILT_IN)
    {
        indexers.insert(0, Arc::new(NyaaIndexer::new()));
    }
    (indexers, errors)
}

impl IndexerRegistry {
    /// A registry holding one Nyaa indexer.
    pub fn new() -> Self {
        Self::with_indexers(vec![Arc::new(NyaaIndexer::new())])
    }

    /// The built-in source plus every extension in the user's data directory.
    pub fn load() -> Self {
        Self::load_from(&extensions_dir())
    }

    /// As [`Self::load`], from a given directory.
    pub fn load_from(dir: &Path) -> Self {
        let mut registry = Self::with_indexers(Vec::new());
        registry.dir = dir.to_path_buf();
        registry.reload();
        registry
    }

    /// A registry over an explicit set, for tests.
    pub fn with_indexers(indexers: Vec<Arc<dyn Indexer>>) -> Self {
        Self {
            indexers: RwLock::new(indexers),
            dir: PathBuf::new(),
            errors: RwLock::default(),
            catalog: RwLock::default(),
            changes: tokio::sync::Mutex::new(()),
        }
    }

    /// Re-read the folder. Searches already running keep the set they had.
    fn reload(&self) {
        let (indexers, errors) = load_indexers(&self.dir);
        *self
            .indexers
            .write()
            .unwrap_or_else(PoisonError::into_inner) = indexers;
        *self.errors.write().unwrap_or_else(PoisonError::into_inner) = errors;
    }

    /// The indexers, in search order, as they are right now.
    pub fn indexers(&self) -> Vec<Arc<dyn Indexer>> {
        self.indexers
            .read()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    /// The rows for the extension manager.
    pub fn extensions(&self) -> Vec<ExtensionInfo> {
        manage::rows(
            &self.dir,
            &self.catalog.read().unwrap_or_else(PoisonError::into_inner),
            &self.errors.read().unwrap_or_else(PoisonError::into_inner),
        )
    }

    /// Turn a source on or off.
    pub async fn set_enabled(&self, id: &str, enabled: bool) -> Result<(), String> {
        let _guard = self.changes.lock().await;
        let mut state = manage::State::read(&self.dir);
        if enabled {
            state.disabled.remove(id);
        } else {
            state.disabled.insert(id.to_string());
        }
        state.write(&self.dir)?;
        self.reload();
        Ok(())
    }

    /// Delete an installed extension and keep the updater from restoring it.
    /// Removing `nyaa` leaves the built-in source.
    pub async fn remove(&self, id: &str) -> Result<(), String> {
        let _guard = self.changes.lock().await;
        let mut state = manage::State::read(&self.dir);
        state.removed.insert(id.to_string());
        state.disabled.remove(id);
        state.write(&self.dir)?;
        // Only folders found by listing are deleted; `id` is never a path.
        for folder in manage::folders(&self.dir) {
            if folder.id() == id {
                std::fs::remove_dir_all(&folder.path)
                    .map_err(|e| format!("could not remove: {e}"))?;
            }
        }
        self.reload();
        Ok(())
    }

    /// Fetch the index, so the manager can show what is available.
    async fn refresh_catalog(&self, index_url: &str) -> Result<Vec<IndexEntry>, String> {
        let entries = update::fetch_index(index_url).await?;
        *self.catalog.write().unwrap_or_else(PoisonError::into_inner) = entries.clone();
        Ok(entries)
    }

    /// Install one extension the reader picked.
    pub async fn install(&self, id: &str, index_url: &str) -> Result<(), String> {
        let entries = self.refresh_catalog(index_url).await?;
        let entry = entries
            .iter()
            .find(|e| e.manifest.id == id)
            .ok_or_else(|| format!("{id} is not in the index"))?;
        let _guard = self.changes.lock().await;
        update::install(&self.dir, entry).await?;
        let mut state = manage::State::read(&self.dir);
        state.removed.remove(id);
        state.disabled.remove(id);
        state.write(&self.dir)?;
        self.reload();
        Ok(())
    }

    /// Update what is installed, and install `nyaa` unless it was removed.
    /// Returns the ids that changed.
    pub async fn update(&self, index_url: &str) -> Result<Vec<String>, String> {
        let entries = self.refresh_catalog(index_url).await?;
        let _guard = self.changes.lock().await;
        let updated = update::update_installed(&self.dir, &entries).await;
        if !updated.is_empty() {
            tracing::info!("updated extensions: {}", updated.join(", "));
            self.reload();
        }
        Ok(updated)
    }
}

impl Default for IndexerRegistry {
    fn default() -> Self {
        Self::new()
    }
}

/// What a search across every source came back with.
#[derive(Debug, Clone, Default)]
pub struct SearchOutcome {
    /// One ranked list, each release naming the sources that listed it.
    pub releases: Vec<Release>,
    /// Sources that did not answer.
    pub failed: Vec<String>,
}

/// Query every indexer concurrently and return one ranked list.
///
/// A failing indexer contributes nothing rather than an error: a single dead
/// mirror should not turn a working search into a failure, and one slow source
/// must not delay the others.
pub async fn search_all(
    indexers: &[Arc<dyn Indexer>],
    request: &ReleaseRequest,
    preference: &ReleasePreference,
) -> SearchOutcome {
    // `join_all` polls every search at once. Awaiting them one at a time would
    // add their delays together.
    let searches = indexers.iter().map(|indexer| async move {
        (
            indexer.name(),
            search(indexer.as_ref(), request, preference).await,
        )
    });

    let mut merged: Vec<Release> = Vec::new();
    let mut failed = Vec::new();
    for (name, result) in futures_util::future::join_all(searches).await {
        match result {
            Ok(mut found) => {
                for release in &mut found {
                    release.sources = vec![name.to_string()];
                }
                merged.append(&mut found);
            }
            Err(error) => {
                tracing::warn!("source {name} failed: {error}");
                failed.push(name.to_string());
            }
        }
    }
    // Two sources may list the same torrent. De-duplication keeps the first,
    // so put the copy that knows its seeders there.
    merged.sort_by_key(|release| std::cmp::Reverse(release.seeders));
    dedupe(&mut merged);

    // Each indexer already ranked its own results; re-ranking the merged set
    // puts a better release from the second indexer above a worse one from the
    // first, which per-indexer ranking cannot do.
    rank::rank(&mut merged, preference);
    SearchOutcome {
        releases: merged,
        failed,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::{ReleaseSource, Resolution};

    fn release_named(title: &str) -> Release {
        Release {
            title: title.to_string(),
            indexer: "nyaa".into(),
            sources: Vec::new(),
            magnet_uri: "magnet:?xt=urn:btih:cab507494d02ebb1178b38f2e9d7be299c86b862".into(),
            torrent_url: None,
            info_hash: None,
            size_bytes: None,
            seeders: Some(10),
            leechers: None,
            published_at: None,
            resolution: Resolution::R1080p,
            source: ReleaseSource::WebDl,
            remux: false,
            trusted: false,
            parsed: parse::parse_release(title),
            score: 0,
        }
    }

    #[test]
    fn queries_include_a_padded_episode_spelling() {
        let request = ReleaseRequest {
            titles: vec!["Show".into()],
            episode: Some(5),
            absolute_episode: None,
            mode: SearchMode::Episodes,
        };
        let built = request.queries();
        assert!(built.contains(&"Show S01E05".to_string()), "got {built:?}");
        assert!(built.contains(&"Show 05".to_string()), "got {built:?}");
    }

    #[test]
    fn queries_without_an_episode_are_just_the_titles() {
        let request = ReleaseRequest {
            titles: vec!["  Show  ".into()],
            episode: None,
            absolute_episode: None,
            mode: SearchMode::Episodes,
        };
        assert_eq!(request.queries(), vec!["Show".to_string()]);
    }

    #[test]
    fn dedupe_drops_the_same_info_hash_twice() {
        let mut releases = vec![
            release_named("[G] Show - 05 [1080p]"),
            release_named("[G] Show - 05 [1080p]"),
        ];
        // Give both the same hash, as two indexers reporting one torrent would.
        for release in releases.iter_mut() {
            release.info_hash = Some("AABBCC".into());
        }

        dedupe(&mut releases);
        assert_eq!(releases.len(), 1);
    }

    #[test]
    fn dedupe_compares_hashes_case_insensitively() {
        let mut releases = vec![
            release_named("[G] Show - 05 [1080p]"),
            release_named("[G] Another Name - 05 [1080p]"),
        ];
        releases[0].info_hash = Some("AABBCC".into());
        releases[1].info_hash = Some("aabbcc".into());

        dedupe(&mut releases);
        assert_eq!(releases.len(), 1);
    }

    #[test]
    fn dedupe_falls_back_to_the_release_name() {
        let mut releases = vec![
            release_named("[G] Show_05 [1080p]"),
            release_named("[G] Show.05 [1080p]"),
        ];
        // No hash on either, and normalise folds `_` and `.` to a space, so
        // the two names are the same upload.
        dedupe(&mut releases);
        assert_eq!(releases.len(), 1);
    }

    #[test]
    fn dedupe_keeps_genuinely_different_releases() {
        let mut releases = vec![
            release_named("[G] Show - 05 [1080p]"),
            release_named("[G] Show - 05 [720p]"),
        ];
        dedupe(&mut releases);
        assert_eq!(releases.len(), 2);
    }

    #[test]
    fn refine_drops_other_episodes_and_ranks_the_rest() {
        let request = ReleaseRequest {
            titles: vec!["Show".into()],
            episode: Some(5),
            absolute_episode: None,
            mode: SearchMode::Episodes,
        };
        let preference = ReleasePreference::default();

        let releases = vec![
            release_named("[G] Show - 09 [1080p]"),
            release_named("[G] Show - 05 [480p]"),
            release_named("[G] Show - 05 [1080p]"),
        ];

        let refined = refine(releases, &request, &preference);

        assert_eq!(refined.len(), 2, "only episode 5 survives");
        assert!(
            refined[0].title.contains("1080p"),
            "the preferred resolution should be first"
        );
    }

    #[test]
    fn as_match_defaults_a_season_less_title_to_season_one() {
        // A season-1 entry is titled without a marker, but its releases are named
        // `S01E01`, so the matcher must be told season 1 to reject `S02E01`.
        let request = ReleaseRequest {
            titles: vec!["Mushoku Tensei: Jobless Reincarnation".into()],
            episode: Some(5),
            absolute_episode: None,
            mode: SearchMode::Episodes,
        };
        let matcher = request.as_match().expect("an episode was requested");
        assert_eq!(matcher.season, Some(1));
        assert_eq!(matcher.episode, 5);
    }

    #[test]
    fn as_match_takes_the_season_the_title_states() {
        let request = ReleaseRequest {
            titles: vec!["Mushoku Tensei: Jobless Reincarnation Season 3".into()],
            episode: Some(9),
            absolute_episode: None,
            mode: SearchMode::Episodes,
        };
        let matcher = request.as_match().expect("an episode was requested");
        assert_eq!(matcher.season, Some(3));
    }

    #[test]
    fn as_match_takes_the_season_from_a_later_title_form() {
        // The preferred form states no season; the English one does. The
        // matcher must honour it rather than defaulting to season 1.
        let request = ReleaseRequest {
            titles: vec![
                "Re:Zero kara Hajimeru Isekai Seikatsu".into(),
                "Re:ZERO -Starting Life in Another World- Season 4".into(),
            ],
            episode: Some(17),
            absolute_episode: None,
            mode: SearchMode::Episodes,
        };
        let matcher = request.as_match().expect("an episode was requested");
        assert_eq!(matcher.season, Some(4));
    }

    #[test]
    fn as_match_threads_the_absolute_episode() {
        // Both numbers reach the matcher, so a later cour's releases are
        // accepted under either spelling.
        let request = ReleaseRequest {
            titles: vec!["Show Season 2".into()],
            episode: Some(1),
            absolute_episode: Some(13),
            mode: SearchMode::Episodes,
        };
        let matcher = request.as_match().expect("an episode was requested");
        assert_eq!(matcher.episode, 1);
        assert_eq!(matcher.absolute_episode, Some(13));
        assert_eq!(matcher.season, Some(2));
    }

    #[test]
    fn as_match_defaults_the_absolute_number_to_the_episode() {
        // With no separate absolute number the two agree, which is the ordinary
        // season case.
        let request = ReleaseRequest {
            titles: vec!["Show".into()],
            episode: Some(5),
            absolute_episode: None,
            mode: SearchMode::Episodes,
        };
        let matcher = request.as_match().expect("an episode was requested");
        assert_eq!(matcher.absolute_episode, Some(5));
    }

    #[test]
    fn as_match_is_none_without_an_episode() {
        // A film search must not acquire a season.
        let request = ReleaseRequest {
            titles: vec!["Some Movie".into()],
            episode: None,
            absolute_episode: None,
            mode: SearchMode::Episodes,
        };
        assert!(request.as_match().is_none());
    }

    #[test]
    fn refine_keeps_a_season_one_release_and_drops_a_season_two_one() {
        let request = ReleaseRequest {
            titles: vec!["Show".into()],
            episode: Some(5),
            absolute_episode: None,
            mode: SearchMode::Episodes,
        };
        let preference = ReleasePreference::default();

        let releases = vec![
            release_named("[G] Show S02E05 [1080p]"),
            release_named("[G] Show S01E05 [1080p]"),
        ];

        let refined = refine(releases, &request, &preference);

        assert_eq!(refined.len(), 1, "only the season-1 release survives");
        assert!(refined[0].title.contains("S01E05"));
    }

    #[test]
    fn refine_keeps_an_sxxexx_release_for_the_wanted_episode() {
        // The end-to-end case the query fan-out exists for: a release named
        // `S03E09` must survive filtering for episode 9 of a season-3 title.
        let request = ReleaseRequest {
            titles: vec!["Mushoku Tensei: Jobless Reincarnation Season 3".into()],
            episode: Some(9),
            absolute_episode: None,
            mode: SearchMode::Episodes,
        };
        let preference = ReleasePreference::default();

        let releases = vec![
            release_named("[SubsPlease] Mushoku Tensei - 09 [1080p]"),
            release_named("[SubsPlease] Mushoku Tensei S03E09 [1080p]"),
            release_named("[SubsPlease] Mushoku Tensei S03E10 [1080p]"),
        ];

        let refined = refine(releases, &request, &preference);

        assert_eq!(refined.len(), 2, "episode 9 survives, episode 10 does not");
        assert!(
            refined.iter().any(|r| r.title.contains("S03E09")),
            "the SxxExx spelling must be kept: {refined:?}"
        );
    }

    #[test]
    fn refine_in_packs_mode_keeps_packs_and_drops_episodes() {
        // The whole point of the mode: an episode search rejects a season pack,
        // so a pack search is the only way to surface one.
        let request = ReleaseRequest {
            titles: vec!["Great Teacher Onizuka".into()],
            episode: Some(1),
            absolute_episode: None,
            mode: SearchMode::Packs,
        };
        let preference = ReleasePreference::default();

        let releases = vec![
            release_named("GTO Great Teacher Onizuka S01 1080p NF WEB-DL -VARYG"),
            release_named("[Group] Great Teacher Onizuka 01-43 [480p] (Batch)"),
            release_named("[SubsPlease] Great Teacher Onizuka - 01 [1080p]"),
        ];

        let refined = refine(releases, &request, &preference);

        assert_eq!(refined.len(), 2, "only the two packs survive: {refined:?}");
        assert!(
            refined.iter().all(|r| !r.title.contains("- 01 ")),
            "the single episode must be gone: {refined:?}"
        );
    }

    #[test]
    fn refine_in_episode_mode_still_drops_packs() {
        // The regression guard: adding Packs must not loosen Episodes.
        let request = ReleaseRequest {
            titles: vec!["Show".into()],
            episode: Some(5),
            absolute_episode: None,
            mode: SearchMode::Episodes,
        };
        let preference = ReleasePreference::default();

        let releases = vec![
            release_named("[G] Show S01 1080p"),
            release_named("[G] Show - 05 [1080p]"),
        ];

        let refined = refine(releases, &request, &preference);

        assert_eq!(refined.len(), 1, "only episode 5 survives: {refined:?}");
        assert!(refined[0].title.contains("- 05"));
    }

    #[tokio::test]
    async fn search_fans_out_over_the_query_variants_and_dedupes() {
        // The stub returns the same release for every query, as a real indexer
        // would for overlapping spellings. The pipeline must collapse them.
        struct CountingIndexer;

        #[async_trait::async_trait]
        impl Indexer for CountingIndexer {
            fn name(&self) -> &str {
                "counting"
            }

            async fn search(&self, _query: &str) -> Result<Vec<Release>, IndexerError> {
                Ok(vec![release_named("[G] Show S01E05 [1080p]")])
            }
        }

        let request = ReleaseRequest {
            titles: vec!["Show".into(), "Shou".into()],
            episode: Some(5),
            absolute_episode: None,
            mode: SearchMode::Episodes,
        };

        let found = search(&CountingIndexer, &request, &ReleasePreference::default())
            .await
            .expect("stub should succeed");

        assert!(
            request.queries().len() > 1,
            "the request should fan out: {:?}",
            request.queries()
        );
        assert_eq!(found.len(), 1, "the repeat must be de-duplicated");
    }

    #[tokio::test]
    async fn search_all_queries_the_indexers_at_the_same_time() {
        // Each search waits for the other to start, so running them one after
        // another would never finish.
        struct Waits(Arc<tokio::sync::Barrier>);

        #[async_trait::async_trait]
        impl Indexer for Waits {
            fn name(&self) -> &str {
                "waits"
            }

            async fn search(&self, _query: &str) -> Result<Vec<Release>, IndexerError> {
                self.0.wait().await;
                Ok(Vec::new())
            }
        }

        let barrier = Arc::new(tokio::sync::Barrier::new(2));
        let indexers: Vec<Arc<dyn Indexer>> = vec![
            Arc::new(Waits(Arc::clone(&barrier))),
            Arc::new(Waits(barrier)),
        ];
        let request = ReleaseRequest {
            titles: vec!["Show".into()],
            episode: None,
            absolute_episode: None,
            mode: SearchMode::Episodes,
        };

        tokio::time::timeout(
            std::time::Duration::from_secs(5),
            search_all(&indexers, &request, &ReleasePreference::default()),
        )
        .await
        .expect("the searches must overlap");
    }

    /// An extension folder whose module compiles; it is never called.
    fn put_extension(dir: &Path, folder: &str, id: &str) {
        let path = dir.join(folder);
        std::fs::create_dir(&path).unwrap();
        std::fs::write(path.join("extension.wasm"), b"\0asm\x01\0\0\0").unwrap();
        let manifest = format!(
            r#"{{"id":"{id}","name":"x","version":"1.0.0","api_version":1,"allowed_hosts":[]}}"#
        );
        std::fs::write(path.join("manifest.json"), manifest).unwrap();
    }

    fn names(registry: &IndexerRegistry) -> Vec<String> {
        registry
            .indexers()
            .iter()
            .map(|i| i.name().to_string())
            .collect()
    }

    #[tokio::test]
    async fn disabling_and_removing_change_what_is_searched_and_persist() {
        let dir = tempfile::tempdir().expect("temp dir");
        put_extension(dir.path(), "demo", "demo");
        put_extension(dir.path(), ".other.new", "other");
        let registry = IndexerRegistry::load_from(dir.path());
        assert_eq!(names(&registry), ["nyaa", "demo"]);

        registry.set_enabled("nyaa", false).await.unwrap();
        assert_eq!(names(&IndexerRegistry::load_from(dir.path())), ["demo"]);
        assert!(!registry.extensions()[0].enabled);

        registry.set_enabled("nyaa", true).await.unwrap();
        registry.remove("demo").await.unwrap();
        assert_eq!(names(&registry), ["nyaa"]);
        assert!(!dir.path().join("demo").exists());
        assert!(manage::State::read(dir.path()).removed.contains("demo"));
    }

    #[test]
    fn a_broken_extension_is_listed_with_its_error() {
        let dir = tempfile::tempdir().expect("temp dir");
        put_extension(dir.path(), "demo", "demo");
        std::fs::write(dir.path().join("demo/extension.wasm"), b"junk").unwrap();

        let rows = IndexerRegistry::load_from(dir.path()).extensions();

        let demo = rows.iter().find(|r| r.id == "demo").expect("listed");
        assert!(demo.error.is_some());
    }

    #[test]
    fn refine_without_an_episode_keeps_everything() {
        let request = ReleaseRequest {
            titles: vec!["Show".into()],
            episode: None,
            absolute_episode: None,
            mode: SearchMode::Episodes,
        };
        let preference = ReleasePreference::default();

        let releases = vec![
            release_named("[G] Show - 05 [1080p]"),
            release_named("[G] Show Batch [1080p]"),
        ];

        let refined = refine(releases, &request, &preference);
        assert_eq!(refined.len(), 2);
    }

    #[test]
    fn refine_of_an_empty_search_is_empty() {
        let request = ReleaseRequest {
            titles: vec!["Show".into()],
            episode: Some(1),
            absolute_episode: None,
            mode: SearchMode::Episodes,
        };
        let preference = ReleasePreference::default();

        assert!(refine(Vec::new(), &request, &preference).is_empty());
    }

    /// A stub indexer proves `search` wires the pipeline without a network.
    struct StubIndexer {
        releases: Vec<Release>,
    }

    #[async_trait::async_trait]
    impl Indexer for StubIndexer {
        fn name(&self) -> &str {
            "stub"
        }

        async fn search(&self, _query: &str) -> Result<Vec<Release>, IndexerError> {
            Ok(self.releases.clone())
        }
    }

    #[tokio::test]
    async fn search_fetches_filters_and_ranks() {
        let indexer = StubIndexer {
            releases: vec![
                release_named("[G] Show - 05 [1080p]"),
                release_named("[G] Show - 05 [480p]"),
                release_named("[G] Show - 06 [1080p]"),
            ],
        };

        let request = ReleaseRequest {
            titles: vec!["Show".into()],
            episode: Some(5),
            absolute_episode: None,
            mode: SearchMode::Episodes,
        };
        let releases = search(&indexer, &request, &ReleasePreference::default())
            .await
            .expect("stub should succeed");

        assert_eq!(releases.len(), 2);
        assert!(releases[0].title.contains("1080p"));
    }
}
