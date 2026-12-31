//! Where the reader's preferences are kept between runs.
//!
//! A plain JSON file in the OS data directory, alongside the token and
//! last-played stores and written the same way (temp file + atomic rename).
//! Not a credential, so it is not permission-restricted.
//!
//! Every field is optional on disk and has a default, so a settings file
//! written by an older build still parses and a missing file simply means
//! "everything at its default".

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};

use crate::types::Resolution;

/// The reader's subtitle appearance, persisted across episodes and launches.
///
/// Every field has a default, so a settings file written before subtitle
/// themes existed still parses. The frontend normalises and clamps every value
/// before sending it back; these types just keep the shape stable on disk.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SubtitleStyle {
    /// Font family name passed to mpv's `sub-font`.
    pub font_family: String,
    /// Multiplier for `sub-scale`.
    pub scale: f64,
    pub bold: bool,
    pub italic: bool,
    /// Extra letter spacing, in scaled pixels (`sub-spacing`).
    pub spacing: f64,
    /// Text opacity, 0..1 (applied to the text colour alpha).
    pub opacity: f64,
    /// Text colour as `#rrggbb`.
    pub color: String,
    /// Outline colour as `#rrggbb`.
    pub outline_color: String,
    /// Outline thickness in scaled pixels (`sub-outline-size`).
    pub outline_size: f64,
    /// Shadow/background colour as `#rrggbb`.
    pub shadow_color: String,
    /// Shadow size, or box padding when a background box is enabled.
    pub shadow_size: f64,
    /// Whether to draw a background box behind subtitles.
    pub box_enabled: bool,
    /// Background box opacity, 0..1.
    pub box_opacity: f64,
    /// Vertical anchor: `"bottom"`, `"lower"`, `"middle"` or `"top"`.
    pub position: String,
    /// Additional vertical offset in percent of viewport height; positive
    /// values raise the subtitles.
    pub position_offset: f64,
    /// Horizontal alignment for plain-text subtitles: `"left"`, `"center"`
    /// or `"right"`.
    pub align_x: String,
    /// Horizontal screen margin in scaled pixels (`sub-margin-x`).
    pub margin_x: f64,
    /// Whether to force the theme onto styled ASS subtitles
    /// (`sub-ass-override=force`). Off by default so typesetting survives.
    pub force_ass: bool,
}

impl Default for SubtitleStyle {
    fn default() -> Self {
        Self {
            font_family: "sans-serif".to_string(),
            scale: 1.0,
            bold: false,
            italic: false,
            spacing: 0.0,
            opacity: 1.0,
            color: "#FFFFFF".to_string(),
            outline_color: "#000000".to_string(),
            outline_size: 1.65,
            shadow_color: "#000000".to_string(),
            shadow_size: 0.0,
            box_enabled: false,
            box_opacity: 0.55,
            position: "bottom".to_string(),
            position_offset: 0.0,
            align_x: "center".to_string(),
            margin_x: 19.0,
            force_ass: false,
        }
    }
}

/// The whole of the reader's preferences.
///
/// `rename_all = "camelCase"` so the wire shape the frontend sees and the file
/// on disk agree, and so no separate DTO is needed. `default` on the struct
/// means every missing field falls back to [`Settings::default`].
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Settings {
    /// The external player binary, e.g. `mpv` or `flatpak`.
    pub player: String,
    /// Extra arguments passed before the stream URL, e.g.
    /// `["run", "io.mpv.Mpv"]` for a flatpak wrapper. Never shell-parsed; each
    /// element is one argv entry.
    pub player_args: Vec<String>,
    /// Where downloaded pieces are written, or `None` for the default temp
    /// directory. An explicit path wins over `KITSUNE_DOWNLOAD_DIR`.
    pub download_dir: Option<String>,
    /// Where permanently downloaded episodes are stored, or `None` for the
    /// default (`~/Videos/Kitsune`). Distinct from `download_dir`, which is
    /// the torrent cache for streaming.
    pub library_dir: Option<String>,
    /// Download bandwidth cap in KiB/s, or `None` for unlimited.
    ///
    /// Applied when the torrent session starts, because librqbit exposes no
    /// setter on a live session. 0 and absent both mean unlimited.
    pub download_limit_kbps: Option<u32>,
    /// Upload bandwidth cap in KiB/s, or `None` for unlimited.
    pub upload_limit_kbps: Option<u32>,
    /// How many downloads may transfer at once.
    ///
    /// This is the INSTANT bandwidth lever: capping concurrency limits total
    /// throughput without rebuilding the session, which the byte-rate cap
    /// cannot do. 0 means "use the default" (1).
    pub max_concurrent_downloads: u32,
    /// Resolutions to prefer, in order. Mirrors `ReleasePreference`.
    pub preferred_resolutions: Vec<Resolution>,
    /// Releases below this many seeders are dropped when better ones exist.
    pub min_seeders: u32,
    /// Whether to ask which player to use before launching.
    ///
    /// `true` (the default) shows the picker at the threshold. `false` launches
    /// the stored [`Settings::player`] straight away, which is what the
    /// picker's "Always" button sets. The reader can still open the picker by
    /// hand, so this only controls the automatic prompt.
    pub ask_every_time: bool,
    /// `"light"`, `"dark"` or `"system"`.
    pub theme: String,
    /// Player keyboard shortcuts, keyed by action name (e.g. `playPause`).
    ///
    /// A map rather than fixed fields so adding an action needs no schema
    /// change, and so an unknown key written by a newer build is simply
    /// ignored. An absent action falls back to the player's built-in default.
    /// `BTreeMap` so the JSON order is stable and the settings UI is not
    /// reshuffled between saves.
    pub shortcuts: BTreeMap<String, String>,
    /// What to do when a saved watch position exists for an episode being
    /// played: `"ask"` (prompt), `"seek"` (jump automatically), or `"fresh"`
    /// (always start at 0).
    pub resume_behavior: String,
    /// How many seconds to rewind from the saved position when resuming, so
    /// the reader gets a run-up into the scene instead of landing mid-line.
    /// A whole number; the UI accepts 0 and large values (e.g. 75).
    pub resume_rewind_seconds: u32,
    /// Whether finishing an episode automatically starts the next one.
    ///
    /// `true` by default, matching the historical end-of-file behaviour. The
    /// next-episode card still appears when this is `false`, so the reader can
    /// choose Continue or Cancel, but playback stops at the end of the file
    /// instead of moving on without a click.
    pub auto_play_next: bool,
    /// Whether Next Ep / auto-next prefers the release that most closely
    /// matches the one playing (same group, quality, audio, codecs and
    /// subtitles) instead of showing the release list.
    ///
    /// `true` by default. Turning it off leaves Next Ep working, but it goes
    /// straight to the normal next-episode release list. Even when on, an
    /// automatic selection without a reliable match falls back to that list.
    pub auto_pick_similar_next_release: bool,
    /// Whether to show the elapsed/total and current-time pills in the
    /// corners of a fullscreen video once the header and control bar have
    /// hidden themselves. Windowed playback already shows the real controls,
    /// so this only affects fullscreen. Defaults to `false`, matching the
    /// historical behaviour.
    pub fullscreen_timecode: bool,
    /// Which pair of times the fullscreen timecode pill shows:
    /// `"elapsed"` (position / total, the historical behaviour),
    /// `"remaining"` (remaining / total), or `"elapsed_remaining"`
    /// (position / remaining).
    ///
    /// A `String` like `theme` and `resume_behavior`: the vocabulary belongs
    /// to the frontend, and an unrecognised value (a newer build, a typo, a
    /// hand-edited file) must fall back to `"elapsed"` in the UI rather than
    /// fail the whole file's decode.
    pub timecode_format: String,
    /// Whether the speed test reports download speed in binary units
    /// (MiB/s) rather than decimal megabits (Mbps).
    ///
    /// Both are correct; they answer different questions. Mbps is how
    /// connections are sold, MiB/s is the unit the app already uses for
    /// torrent sizes and download rates, so a reader comparing a speed result
    /// against a file size can pick the matching one. Defaults to `false`,
    /// which keeps the familiar "42 Mbps" reading.
    pub use_binary_units: bool,
    /// Which title form the UI shows: `"english"` or `"romaji"`.
    ///
    /// A `String` rather than an enum, matching `theme` and `resume_behavior`:
    /// the vocabulary belongs to the frontend, and an unrecognised value must
    /// degrade to a usable default rather than fail the whole file's decode.
    /// Read through [`Settings::title_language`], which validates it.
    pub title_language: String,
    /// Which metadata source reads should prefer.
    ///
    /// `"anilist"` (the default) uses AniList and falls back to Kitsu when it
    /// is rate limited or down. `"kitsu"` uses Kitsu directly, which is what a
    /// reader wants when AniList is having a bad day and they would rather not
    /// pay a timeout first.
    ///
    /// A `String` like `theme`, and read through
    /// [`Settings::metadata_source`], for the same reason: an unrecognised
    /// value must degrade rather than fail the whole file.
    ///
    /// Writes are unaffected either way -- the reader's list is AniList's, and
    /// Kitsu has no token to write with.
    pub metadata_source: String,
    /// Whether playback streams from a bounded RAM buffer instead of writing
    /// pieces to disk.
    ///
    /// When on, a play is fetched into an in-memory LRU cache (see
    /// [`Settings::ram_buffer_mib`]) and NOTHING is written to the disk: no
    /// pieces, no partial files, no resume data. The cache is shared by every
    /// simultaneously streaming episode and evicts least-recently-used data
    /// first, so memory stays at the cap however long the release is.
    /// Permanent downloads always go to disk, whatever this says.
    /// Defaults to `true`: streaming without touching the disk is the reason
    /// the feature exists.
    pub ram_streaming: bool,
    /// Size of the RAM streaming buffer in MiB, across all streams combined.
    ///
    /// Read through [`Settings::ram_buffer_bytes`], which clamps it to a
    /// usable range (48..=4096) so a typo or a hand-edited file cannot
    /// produce a buffer a single piece would not fit in.
    pub ram_buffer_mib: u32,
    /// Free space to keep on the download volume before classic (disk)
    /// streaming is used.
    ///
    /// Disk mode needs the episode's bytes plus headroom for the rest of the
    /// system. When the volume cannot spare this much, playback falls back to
    /// RAM automatically rather than filling the disk. Read through
    /// [`Settings::reserve_bytes`]. Defaults to 2 GiB.
    pub disk_reserve_mib: u32,
    /// First TCP port tried by the LAN cast bridge (DLNA and Chromecast).
    ///
    /// The bridge tries this port and the next nine so a firewall rule can be
    /// written once and survive restarts. Read through [`Settings::cast_port`],
    /// which clamps hand-edited values; 0 asks for an ephemeral port.
    pub cast_port: u16,
    /// Subtitle appearance (colour, outline, font, position) persisted across
    /// launches.
    pub subtitle_style: SubtitleStyle,
    /// Whether the episode loading screen shows a work's transparent title
    /// logo instead of the plain text title, when one can be loaded.
    ///
    /// Defaults to `true`. A missing logo, a failed image load, or turning
    /// this off all fall back to the plain text title.
    pub enable_clear_logos: bool,
    /// Whether Kitsune quietly asks GitHub for a newer release at startup.
    ///
    /// The check is throttled to once every 24 hours by
    /// [`crate::update::UpdateStateStore`], and a check never installs
    /// anything: the reader still confirms the download and restart. A manual
    /// "Check now" in Settings works whatever this says. Defaults to `true`
    /// because an updater the reader has to discover is not an updater.
    pub auto_check_updates: bool,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            player: crate::player::DEFAULT_PLAYER.to_string(),
            player_args: Vec::new(),
            download_dir: None,
            library_dir: None,
            download_limit_kbps: None,
            upload_limit_kbps: None,
            max_concurrent_downloads: 1,
            // Matches `ReleasePreference::default`: 1080p then 720p, no floor.
            preferred_resolutions: vec![Resolution::R1080p, Resolution::R720p],
            min_seeders: 0,
            // Ask by default: the picker is opt-out, so an existing reader sees
            // no change and a new one gets the choice.
            ask_every_time: true,
            theme: "system".to_string(),
            // Empty means "use the player's built-in defaults"; the UI writes
            // only the actions the reader actually changes.
            shortcuts: BTreeMap::new(),
            // Ask before seeking: the reader may want to start the episode
            // over, so a silent jump would be surprising.
            resume_behavior: "ask".to_string(),
            // 20s back by default: enough context without losing much.
            resume_rewind_seconds: 20,
            // Preserve the existing end-of-file auto-advance unless the
            // reader opts out.
            auto_play_next: true,
            // Match the next episode's release to the one playing by default;
            // fall back to the release list whenever that is uncertain.
            auto_pick_similar_next_release: true,
            // Off by default: the pills are a preference, not a correction.
            fullscreen_timecode: false,
            // Elapsed / total by default: what the pill showed before the
            // format became configurable.
            timecode_format: "elapsed".to_string(),
            // Mbps by default: it is how connections are sold, and what the
            // result has always read as. MiB/s is opt-in.
            use_binary_units: false,
            // English first: that is what every surface showed before this
            // setting existed, so an existing reader sees no change.
            title_language: "english".to_string(),
            // AniList preferred, with Kitsu as the safety net. That is the
            // behaviour before this setting existed, plus a fallback.
            metadata_source: "anilist".to_string(),
            // Stream from RAM by default: playback never touches the disk,
            // which is the whole point of the feature. The prototype proved
            // the design; the default follows it.
            ram_streaming: true,
            // 256 MiB, matching the prototype's default buffer.
            ram_buffer_mib: 256,
            // 2 GiB of headroom: enough that a disk stream does not fill the
            // volume and break everything else on it.
            disk_reserve_mib: 2048,
            cast_port: crate::torrent::DEFAULT_CAST_PORT,
            subtitle_style: SubtitleStyle::default(),
            // On by default: artwork makes the detail hero more recognisable,
            // and everything falls back to the text title when unavailable.
            enable_clear_logos: true,
            // On by default: a silent, throttled check is how the reader
            // learns about security fixes without watching the Releases page.
            auto_check_updates: true,
        }
    }
}

impl Settings {
    /// The title form to display, validated.
    ///
    /// Only `"romaji"` and `"english"` are meaningful; anything else -- a value
    /// written by a newer build, a typo, or a hand-edited file -- falls back to
    /// `"english"` rather than propagating garbage into the UI. Same
    /// clamp-don't-trust stance.
    pub fn title_language(&self) -> &str {
        match self.title_language.as_str() {
            "romaji" => "romaji",
            _ => "english",
        }
    }

    /// The metadata source to read from, validated.
    ///
    /// Anything that is not exactly `"kitsu"` means AniList-preferred. That
    /// direction of defaulting is deliberate: an unrecognised value should
    /// leave the reader on the source that has the full feature set, not
    /// silently move them to the one missing tags and recommendations.
    pub fn metadata_source(&self) -> MetadataSource {
        match self.metadata_source.as_str() {
            "kitsu" => MetadataSource::Kitsu,
            _ => MetadataSource::AniList,
        }
    }

    /// The RAM streaming buffer size in bytes, clamped.
    ///
    /// The clamp is the same one [`crate::torrent::RamBufferConfig::from_mib`]
    /// applies, so a hand-edited `ram_buffer_mib` cannot produce a pool
    /// smaller than a couple of pieces or larger than anything a reader
    /// needs.
    pub fn ram_buffer_bytes(&self) -> u64 {
        crate::torrent::RamBufferConfig::from_mib(self.ram_buffer_mib).buffer_bytes
    }

    /// First cast port to try, clamped so the whole range fits in a u16.
    ///
    /// 0 is preserved because it means "let the OS choose"; every other value
    /// is clamped into a usable port range. The UI always displays the port
    /// that was actually bound.
    pub fn cast_port(&self) -> u16 {
        if self.cast_port == 0 {
            return 0;
        }
        let last_start = u16::MAX - (crate::torrent::CAST_PORT_RANGE - 1);
        self.cast_port.clamp(1024, last_start)
    }

    /// The free-space reserve in bytes, for the disk-mode space check.
    ///
    /// No clamp: a reader who wants 0 gets 0 (disk streaming may fill the
    /// volume), and a huge value simply makes RAM the choice more often.
    pub fn reserve_bytes(&self) -> u64 {
        u64::from(self.disk_reserve_mib) * 1024 * 1024
    }
}

/// Which metadata source the reader asked for.
///
/// Read through [`Settings::metadata_source`]; this type exists so call sites
/// match on a variant rather than comparing strings.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MetadataSource {
    /// Prefer AniList, falling back to Kitsu when it is unavailable.
    AniList,
    /// Use Kitsu directly, without paying an AniList timeout first.
    Kitsu,
}

/// Reads and writes the settings file.
pub struct SettingsStore {
    path: PathBuf,
}

impl SettingsStore {
    /// The store at the default location for this platform.
    ///
    /// Falls back to the temp directory when the OS reports no data directory,
    /// matching the other stores: the app keeps working and the settings simply
    /// do not survive a reboot.
    pub fn new() -> Self {
        let path = dirs::data_dir()
            .unwrap_or_else(std::env::temp_dir)
            .join("kitsune")
            .join("settings.json");

        Self { path }
    }

    /// A store at an explicit path, for tests.
    pub fn at(path: impl Into<PathBuf>) -> Self {
        Self { path: path.into() }
    }

    /// The stored settings, or the defaults.
    ///
    /// A missing file, unreadable file, or malformed JSON all mean "defaults"
    /// rather than an error: there is nothing a caller could do about a corrupt
    /// preferences file except rewrite it, and refusing to start over one would
    /// be worse.
    pub fn read(&self) -> Settings {
        let Ok(text) = std::fs::read_to_string(&self.path) else {
            return Settings::default();
        };
        serde_json::from_str(&text).unwrap_or_default()
    }

    /// Replace the stored settings.
    pub fn write(&self, settings: &Settings) -> Result<()> {
        self.write_bytes(settings)
    }

    /// Path the store reads and writes, for tests and diagnostics.
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Serialise and write, creating the directory if needed.
    ///
    /// Written to a sibling temp file and renamed into place, so a crash
    /// mid-write cannot leave a half-written settings file behind -- the same
    /// reasoning as `TokenStore`.
    fn write_bytes(&self, settings: &Settings) -> Result<()> {
        let dir = self
            .path
            .parent()
            .context("settings path has no parent directory")?;

        std::fs::create_dir_all(dir)
            .with_context(|| format!("failed to create {}", dir.display()))?;

        let json = serde_json::to_string_pretty(settings).context("failed to encode settings")?;

        let temp = self.path.with_extension("json.tmp");
        std::fs::write(&temp, json)
            .with_context(|| format!("failed to write {}", temp.display()))?;

        std::fs::rename(&temp, &self.path).with_context(|| {
            format!(
                "failed to move {} into {}",
                temp.display(),
                self.path.display()
            )
        })?;

        Ok(())
    }
}

impl Default for SettingsStore {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn store() -> (tempfile::TempDir, SettingsStore) {
        let dir = tempfile::tempdir().expect("temp dir");
        let store = SettingsStore::at(dir.path().join("nested").join("settings.json"));
        (dir, store)
    }

    #[test]
    fn a_fresh_store_returns_defaults() {
        let (_dir, store) = store();
        let settings = store.read();
        assert_eq!(settings.player, crate::player::DEFAULT_PLAYER);
        assert_eq!(settings.theme, "system");
        assert!(!settings.preferred_resolutions.is_empty());
    }

    /// The reserve is the only disk headroom the space check uses, so its
    /// default and conversion are pinned: a wrong value would silently make
    /// disk streaming either impossible or dangerously permissive.
    #[test]
    fn the_disk_reserve_defaults_to_two_gib() {
        let settings = Settings::default();
        assert_eq!(settings.disk_reserve_mib, 2048);
        assert_eq!(settings.reserve_bytes(), 2048 * 1024 * 1024);
    }

    /// A hand-edited zero must mean zero, not a fallback to the default: the
    /// reader asked for disk streaming to be allowed to fill the volume.
    #[test]
    fn a_zero_disk_reserve_means_no_headroom() {
        let mut settings = Settings::default();
        settings.disk_reserve_mib = 0;
        assert_eq!(settings.reserve_bytes(), 0);
    }

    #[test]
    fn settings_round_trip() {
        let (_dir, store) = store();
        let settings = Settings {
            player: "flatpak".into(),
            player_args: vec!["run".into(), "io.mpv.Mpv".into()],
            download_dir: Some("/data/anime".into()),
            library_dir: Some("/videos/kitsune".into()),
            download_limit_kbps: Some(2048),
            upload_limit_kbps: Some(128),
            max_concurrent_downloads: 2,
            preferred_resolutions: vec![Resolution::R2160p],
            min_seeders: 5,
            ask_every_time: false,
            theme: "dark".into(),
            shortcuts: [("playPause".to_string(), "K".to_string())]
                .into_iter()
                .collect(),
            resume_behavior: "seek".to_string(),
            resume_rewind_seconds: 35,
            auto_play_next: false,
            auto_pick_similar_next_release: false,
            use_binary_units: true,
            title_language: "romaji".to_string(),
            metadata_source: "kitsu".to_string(),
            fullscreen_timecode: true,
            timecode_format: "remaining".to_string(),
            ram_streaming: false,
            ram_buffer_mib: 128,
            disk_reserve_mib: 512,
            cast_port: 49300,
            enable_clear_logos: false,
            auto_check_updates: false,
            subtitle_style: SubtitleStyle {
                font_family: "serif".into(),
                scale: 1.4,
                bold: true,
                italic: false,
                spacing: 1.5,
                opacity: 0.9,
                color: "#FFE45C".into(),
                outline_color: "#101010".into(),
                outline_size: 2.5,
                shadow_color: "#000000".into(),
                shadow_size: 2.0,
                box_enabled: true,
                box_opacity: 0.6,
                position: "lower".into(),
                position_offset: 4.0,
                align_x: "left".into(),
                margin_x: 28.0,
                force_ass: true,
            },
        };

        store.write(&settings).expect("write");
        assert_eq!(store.read(), settings);
    }

    #[test]
    fn cast_port_defaults_to_a_fixed_range() {
        let settings = Settings::default();
        assert_eq!(settings.cast_port, crate::torrent::DEFAULT_CAST_PORT);
        assert_eq!(settings.cast_port(), crate::torrent::DEFAULT_CAST_PORT);
    }

    #[test]
    fn cast_port_is_clamped_so_the_range_fits() {
        let high = Settings {
            cast_port: u16::MAX,
            ..Default::default()
        };
        assert_eq!(
            high.cast_port(),
            u16::MAX - (crate::torrent::CAST_PORT_RANGE - 1)
        );

        let low = Settings {
            cast_port: 80,
            ..Default::default()
        };
        assert_eq!(low.cast_port(), 1024);

        let ephemeral = Settings {
            cast_port: 0,
            ..Default::default()
        };
        assert_eq!(ephemeral.cast_port(), 0);
    }

    #[test]
    fn timecode_format_defaults_to_elapsed() {
        let (_dir, store) = store();
        assert_eq!(store.read().timecode_format, "elapsed");
    }

    #[test]
    fn metadata_source_defaults_to_anilist() {
        let (_dir, store) = store();
        assert_eq!(store.read().metadata_source(), MetadataSource::AniList);
    }

    #[test]
    fn metadata_source_reads_kitsu_exactly() {
        let (_dir, store) = store();
        std::fs::create_dir_all(store.path().parent().unwrap()).unwrap();
        std::fs::write(store.path(), r#"{"metadataSource":"kitsu"}"#).unwrap();

        assert_eq!(store.read().metadata_source(), MetadataSource::Kitsu);
    }

    /// An unrecognised value must leave the reader on the FULLER source, not
    /// silently move them to the one missing tags and recommendations.
    #[test]
    fn an_unknown_metadata_source_degrades_to_anilist() {
        let (_dir, store) = store();
        std::fs::create_dir_all(store.path().parent().unwrap()).unwrap();
        std::fs::write(store.path(), r#"{"metadataSource":"shikimori"}"#).unwrap();

        assert_eq!(store.read().metadata_source(), MetadataSource::AniList);
    }

    /// A settings file written before `shortcuts` existed must still parse:
    /// the field defaults to empty, so every action keeps its built-in key.
    #[test]
    fn legacy_file_without_shortcuts_reads_as_empty_map() {
        let (_dir, store) = store();
        std::fs::create_dir_all(store.path().parent().unwrap()).unwrap();
        std::fs::write(
            store.path(),
            r#"{"player":"mpv","theme":"dark","readyFraction":0.2}"#,
        )
        .unwrap();

        let s = store.read();
        assert_eq!(s.theme, "dark");
        assert!(s.shortcuts.is_empty());
    }

    #[test]
    fn a_corrupt_file_reads_as_defaults() {
        let (_dir, store) = store();
        std::fs::create_dir_all(store.path().parent().unwrap()).unwrap();
        std::fs::write(store.path(), "{ not json").unwrap();

        assert_eq!(store.read(), Settings::default());
    }

    #[test]
    fn a_partial_file_fills_missing_fields() {
        let (_dir, store) = store();
        std::fs::create_dir_all(store.path().parent().unwrap()).unwrap();
        std::fs::write(store.path(), r#"{"player":"vlc"}"#).unwrap();

        let settings = store.read();
        assert_eq!(settings.player, "vlc");
        // The unset fields fall back rather than failing the whole parse.
        assert_eq!(settings.theme, "system");
    }

    /// A file written by an older build still carrying `readyFraction` must
    /// parse cleanly. The field is gone from `Settings`, and serde ignores
    /// unknown keys by default -- this pins that, because making the struct
    /// `deny_unknown_fields` would otherwise break every existing settings
    /// file on upgrade.
    #[test]
    fn legacy_file_with_ready_fraction_still_reads() {
        let (_dir, store) = store();
        std::fs::create_dir_all(store.path().parent().unwrap()).unwrap();
        std::fs::write(
            store.path(),
            r#"{"player":"mpv","theme":"dark","readyFraction":0.2}"#,
        )
        .unwrap();

        let s = store.read();
        assert_eq!(s.player, "mpv");
        assert_eq!(s.theme, "dark");
    }

    #[test]
    fn ask_every_time_defaults_to_true() {
        // The prompt is opt-out, so an existing reader sees no change.
        assert!(Settings::default().ask_every_time);
    }

    #[test]
    fn title_language_defaults_to_english() {
        // Every surface showed the English-first order before this setting
        // existed, so a fresh install must not change what anyone sees.
        assert_eq!(Settings::default().title_language(), "english");
    }

    #[test]
    fn title_language_accepts_romaji() {
        let mut settings = Settings::default();
        settings.title_language = "romaji".to_string();
        assert_eq!(settings.title_language(), "romaji");
    }

    /// A value this build does not know -- written by a newer one, hand-edited,
    /// or a typo -- must not reach the UI.
    #[test]
    fn an_unknown_title_language_falls_back_to_english() {
        let mut settings = Settings::default();

        for nonsense in ["", "Romaji", "native", "klingon"] {
            settings.title_language = nonsense.to_string();
            assert_eq!(
                settings.title_language(),
                "english",
                "{nonsense:?} should not be usable"
            );
        }
    }

    /// A settings file from before the field existed must still parse, and the
    /// missing key must land on the English default.
    #[test]
    fn a_legacy_file_without_title_language_reads_as_english() {
        let (_dir, store) = store();
        std::fs::create_dir_all(store.path().parent().unwrap()).unwrap();
        std::fs::write(store.path(), r#"{"player":"mpv","theme":"dark"}"#).unwrap();

        let settings = store.read();
        assert_eq!(settings.theme, "dark");
        assert_eq!(settings.title_language(), "english");
    }

    #[test]
    fn title_language_round_trips() {
        let (_dir, store) = store();
        let mut settings = Settings::default();
        settings.title_language = "romaji".to_string();

        store.write(&settings).expect("write");
        assert_eq!(store.read().title_language(), "romaji");
    }

    #[test]
    fn auto_play_next_defaults_to_on() {
        assert!(Settings::default().auto_play_next);
    }

    #[test]
    fn a_legacy_file_without_auto_play_next_keeps_it_on() {
        let (_dir, store) = store();
        std::fs::create_dir_all(store.path().parent().unwrap()).unwrap();
        std::fs::write(store.path(), r#"{"player":"mpv","theme":"dark"}"#).unwrap();

        assert!(store.read().auto_play_next);
    }

    #[test]
    fn auto_play_next_round_trips() {
        let (_dir, store) = store();
        let settings = Settings {
            auto_play_next: false,
            ..Settings::default()
        };

        store.write(&settings).expect("write");
        assert!(!store.read().auto_play_next);
    }

    #[test]
    fn auto_pick_similar_next_release_defaults_to_on() {
        assert!(Settings::default().auto_pick_similar_next_release);
    }

    #[test]
    fn a_legacy_file_without_auto_pick_similar_next_release_keeps_it_on() {
        let (_dir, store) = store();
        std::fs::create_dir_all(store.path().parent().unwrap()).unwrap();
        std::fs::write(store.path(), r#"{"player":"mpv","theme":"dark"}"#).unwrap();

        assert!(store.read().auto_pick_similar_next_release);
    }

    #[test]
    fn auto_pick_similar_next_release_round_trips() {
        let (_dir, store) = store();
        let settings = Settings {
            auto_pick_similar_next_release: false,
            ..Settings::default()
        };

        store.write(&settings).expect("write");
        assert!(!store.read().auto_pick_similar_next_release);
    }

    #[test]
    fn clear_logos_default_to_on() {
        assert!(Settings::default().enable_clear_logos);
    }

    #[test]
    fn a_legacy_file_without_clear_logo_setting_keeps_them_on() {
        let (_dir, store) = store();
        std::fs::create_dir_all(store.path().parent().unwrap()).unwrap();
        std::fs::write(store.path(), r#"{"player":"mpv","theme":"dark"}"#).unwrap();

        assert!(store.read().enable_clear_logos);
    }

    #[test]
    fn clear_logo_preference_round_trips() {
        let (_dir, store) = store();
        let settings = Settings {
            enable_clear_logos: false,
            ..Settings::default()
        };

        store.write(&settings).expect("write");
        assert!(!store.read().enable_clear_logos);
    }

    #[test]
    fn automatic_update_checks_default_to_on() {
        assert!(Settings::default().auto_check_updates);
    }

    /// A file written before the updater existed must still parse, and must
    /// opt in to the silent check rather than silently disabling it.
    #[test]
    fn a_legacy_file_without_update_settings_checks_by_default() {
        let (_dir, store) = store();
        std::fs::create_dir_all(store.path().parent().unwrap()).unwrap();
        std::fs::write(store.path(), r#"{"player":"mpv","theme":"dark"}"#).unwrap();

        let settings = store.read();
        assert_eq!(settings.theme, "dark");
        assert!(settings.auto_check_updates);
    }

    #[test]
    fn automatic_update_checks_round_trip() {
        let (_dir, store) = store();
        let settings = Settings {
            auto_check_updates: false,
            ..Settings::default()
        };

        store.write(&settings).expect("write");
        assert!(!store.read().auto_check_updates);
    }

    #[test]
    fn subtitle_style_defaults_are_stable() {
        let style = SubtitleStyle::default();
        assert_eq!(style.font_family, "sans-serif");
        assert_eq!(style.scale, 1.0);
        assert_eq!(style.color, "#FFFFFF");
        assert_eq!(style.outline_size, 1.65);
        assert_eq!(style.shadow_size, 0.0);
        assert!(!style.box_enabled);
        assert_eq!(style.position, "bottom");
        assert_eq!(style.align_x, "center");
        assert_eq!(style.margin_x, 19.0);
        assert!(!style.force_ass);
    }

    #[test]
    fn a_legacy_file_without_subtitle_style_gets_defaults() {
        let (_dir, store) = store();
        std::fs::create_dir_all(store.path().parent().unwrap()).unwrap();
        std::fs::write(store.path(), r#"{"player":"mpv","theme":"dark"}"#).unwrap();

        let settings = store.read();
        assert_eq!(settings.subtitle_style, SubtitleStyle::default());
    }

    #[test]
    fn a_legacy_subtitle_preset_field_is_ignored() {
        let (_dir, store) = store();
        std::fs::create_dir_all(store.path().parent().unwrap()).unwrap();
        std::fs::write(
            store.path(),
            r#"{"subtitleStyle":{"preset":"cinema","fontFamily":"serif","forceAss":true}}"#,
        )
        .unwrap();

        let style = store.read().subtitle_style;
        assert_eq!(style.font_family, "serif");
        assert!(style.force_ass);
        assert_eq!(style.scale, SubtitleStyle::default().scale);
    }

    #[test]
    fn subtitle_style_round_trips() {
        let (_dir, store) = store();
        let style = SubtitleStyle {
            font_family: "monospace".into(),
            scale: 1.8,
            bold: true,
            italic: true,
            spacing: -1.0,
            opacity: 0.75,
            color: "#AABBCC".into(),
            outline_color: "#112233".into(),
            outline_size: 3.5,
            shadow_color: "#445566".into(),
            shadow_size: 4.0,
            box_enabled: true,
            box_opacity: 0.4,
            position: "middle".into(),
            position_offset: -10.0,
            align_x: "right".into(),
            margin_x: 42.0,
            force_ass: true,
        };
        let settings = Settings {
            subtitle_style: style.clone(),
            ..Settings::default()
        };
        store.write(&settings).expect("write");
        assert_eq!(store.read().subtitle_style, style);
    }
}
