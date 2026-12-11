//! Persisted update-check state.
//!
//! Kept apart from [`crate::settings`] on purpose: a background check updates
//! the timestamp, and writing the whole settings file for that would broadcast
//! a `settingsReady` signal (and, without care, trigger another save) on every
//! launch. This file has one small job -- remember when we last asked GitHub --
//! so it is written only by the updater.

use std::path::{Path, PathBuf};

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};

/// How long an automatic check stays quiet after a successful one.
pub const CHECK_INTERVAL_SECS: u64 = 24 * 60 * 60;

/// The state persisted between launches.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct UpdateState {
    /// Unix seconds of the last successful check. 0 means "never".
    pub last_checked: u64,
    /// A version the reader asked not to be reminded about. Reserved for the
    /// banner's "skip this version" action; absent means nothing is skipped.
    pub skipped_version: Option<String>,
}

impl UpdateState {
    /// Whether an automatic check is due at `now` (unix seconds).
    ///
    /// A clock that moved backwards must not silence updates forever, so a
    /// `lastChecked` in the future is treated as due rather than as "just
    /// checked".
    pub fn is_due(&self, now: u64) -> bool {
        if self.last_checked == 0 || now < self.last_checked {
            return true;
        }
        now - self.last_checked >= CHECK_INTERVAL_SECS
    }

    /// Record a successful check at `now`.
    pub fn record_check(&mut self, now: u64) {
        self.last_checked = now;
    }
}

/// Reads and writes the update state file.
pub struct UpdateStateStore {
    path: PathBuf,
}

impl UpdateStateStore {
    /// The store at the default location for this platform.
    pub fn new() -> Self {
        let path = dirs::data_dir()
            .unwrap_or_else(std::env::temp_dir)
            .join("kitsune")
            .join("update.json");
        Self { path }
    }

    /// A store at an explicit path, for tests.
    pub fn at(path: impl Into<PathBuf>) -> Self {
        Self { path: path.into() }
    }

    /// The stored state, or defaults when the file is missing/corrupt.
    pub fn read(&self) -> UpdateState {
        let Ok(text) = std::fs::read_to_string(&self.path) else {
            return UpdateState::default();
        };
        serde_json::from_str(&text).unwrap_or_default()
    }

    /// Replace the stored state.
    pub fn write(&self, state: &UpdateState) -> Result<()> {
        let dir = self
            .path
            .parent()
            .context("update state path has no parent directory")?;

        std::fs::create_dir_all(dir)
            .with_context(|| format!("failed to create {}", dir.display()))?;

        let json = serde_json::to_string_pretty(state).context("failed to encode update state")?;
        let temp = self.path.with_extension("json.tmp");
        std::fs::write(&temp, json)
            .with_context(|| format!("failed to write {}", temp.display()))?;

        // Windows refuses to rename over an existing file. The state is
        // disposable, so the tiny non-atomic window on that platform is fine;
        // Unix keeps the atomic replace.
        #[cfg(windows)]
        let _ = std::fs::remove_file(&self.path);

        std::fs::rename(&temp, &self.path).with_context(|| {
            format!(
                "failed to move {} into {}",
                temp.display(),
                self.path.display()
            )
        })?;

        Ok(())
    }

    /// Path the store reads and writes, for tests and diagnostics.
    pub fn path(&self) -> &Path {
        &self.path
    }
}

impl Default for UpdateStateStore {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn store() -> (tempfile::TempDir, UpdateStateStore) {
        let dir = tempfile::tempdir().expect("temp dir");
        let store = UpdateStateStore::at(dir.path().join("nested").join("update.json"));
        (dir, store)
    }

    #[test]
    fn a_fresh_store_returns_defaults() {
        let (_dir, store) = store();
        assert_eq!(store.read(), UpdateState::default());
    }

    #[test]
    fn state_round_trips() {
        let (_dir, store) = store();
        let state = UpdateState {
            last_checked: 1_700_000_000,
            skipped_version: Some("1.4.0".into()),
        };
        store.write(&state).expect("write");
        assert_eq!(store.read(), state);
    }

    #[test]
    fn a_corrupt_file_reads_as_defaults() {
        let (_dir, store) = store();
        std::fs::create_dir_all(store.path().parent().unwrap()).unwrap();
        std::fs::write(store.path(), "{ not json").unwrap();
        assert_eq!(store.read(), UpdateState::default());
    }

    #[test]
    fn a_check_is_due_when_never_checked() {
        assert!(UpdateState::default().is_due(1_700_000_000));
    }

    #[test]
    fn a_check_is_not_due_within_the_interval() {
        let state = UpdateState {
            last_checked: 1_700_000_000,
            ..Default::default()
        };
        assert!(!state.is_due(1_700_000_000 + CHECK_INTERVAL_SECS - 1));
    }

    #[test]
    fn a_check_is_due_after_the_interval() {
        let state = UpdateState {
            last_checked: 1_700_000_000,
            ..Default::default()
        };
        assert!(state.is_due(1_700_000_000 + CHECK_INTERVAL_SECS));
    }

    #[test]
    fn a_future_timestamp_is_treated_as_due() {
        let state = UpdateState {
            last_checked: 1_700_000_000,
            ..Default::default()
        };
        assert!(state.is_due(1_699_000_000));
    }
}
