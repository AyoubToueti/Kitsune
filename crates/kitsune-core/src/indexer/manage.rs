//! What the extension manager shows and remembers.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

use kitsune_ext_api::{IndexEntry, Manifest};
use semver::Version;
use serde::{Deserialize, Serialize};

const STATE_FILE: &str = "state.json";

/// The id of the source that is also compiled into the app.
pub(super) const BUILT_IN: &str = "nyaa";

/// The reader's choices, kept beside the extensions.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub(super) struct State {
    /// Installed (or built in) but not searched.
    pub disabled: BTreeSet<String>,
    /// Removed by the reader, so never installed again unless they ask.
    pub removed: BTreeSet<String>,
}

impl State {
    pub fn read(dir: &Path) -> Self {
        std::fs::read_to_string(dir.join(STATE_FILE))
            .ok()
            .and_then(|text| serde_json::from_str(&text).ok())
            .unwrap_or_default()
    }

    pub fn write(&self, dir: &Path) -> Result<(), String> {
        let save = || {
            std::fs::create_dir_all(dir)?;
            let staged = dir.join(".state.json.new");
            std::fs::write(&staged, serde_json::to_vec_pretty(self)?)?;
            std::fs::rename(staged, dir.join(STATE_FILE))
        };
        save().map_err(|e: std::io::Error| format!("could not save: {e}"))
    }
}

/// An extension folder on disk.
pub(super) struct Folder {
    pub path: PathBuf,
    /// `None` when `manifest.json` is missing or unreadable.
    pub manifest: Option<Manifest>,
}

impl Folder {
    /// The manifest's id, or the folder's name when there is no manifest.
    pub fn id(&self) -> String {
        match &self.manifest {
            Some(manifest) => manifest.id.clone(),
            None => self
                .path
                .file_name()
                .unwrap_or_default()
                .to_string_lossy()
                .into_owned(),
        }
    }
}

/// Every extension folder, in name order. `.` folders are work in progress.
pub(super) fn folders(dir: &Path) -> Vec<Folder> {
    let mut paths: Vec<_> = std::fs::read_dir(dir)
        .into_iter()
        .flatten()
        .filter_map(|entry| Some(entry.ok()?.path()))
        .filter(|path| {
            path.is_dir()
                && !path
                    .file_name()
                    .is_some_and(|name| name.to_string_lossy().starts_with('.'))
        })
        .collect();
    paths.sort();
    paths
        .into_iter()
        .map(|path| {
            let manifest = std::fs::read_to_string(path.join("manifest.json"))
                .ok()
                .and_then(|text| serde_json::from_str(&text).ok());
            Folder { path, manifest }
        })
        .collect()
}

/// One row in the extension manager.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ExtensionInfo {
    pub id: String,
    pub name: String,
    pub version: String,
    pub hosts: Vec<String>,
    pub enabled: bool,
    pub installed: bool,
    pub built_in: bool,
    /// A version in the index that can be installed: new or newer.
    pub available: Option<String>,
    /// Why an installed extension is not being used.
    pub error: Option<String>,
}

fn newer(candidate: &str, installed: &str) -> bool {
    match (Version::parse(candidate), Version::parse(installed)) {
        (Ok(candidate), Ok(installed)) => candidate > installed,
        // An unreadable installed version can be replaced.
        (Ok(_), Err(_)) => true,
        _ => false,
    }
}

/// Merge what is on disk, the built-in source and the published index.
/// `errors` holds the load failures, by folder.
pub(super) fn rows(
    dir: &Path,
    catalog: &[IndexEntry],
    errors: &[(PathBuf, String)],
) -> Vec<ExtensionInfo> {
    let state = State::read(dir);
    let mut rows: Vec<ExtensionInfo> = folders(dir)
        .into_iter()
        .map(|folder| {
            let id = folder.id();
            let error = errors
                .iter()
                .find(|(path, _)| *path == folder.path)
                .map(|(_, error)| error.clone());
            let (name, version, hosts) = match folder.manifest {
                Some(m) => (m.name, m.version, m.allowed_hosts),
                None => (id.clone(), String::new(), Vec::new()),
            };
            ExtensionInfo {
                enabled: !state.disabled.contains(&id),
                id,
                name,
                version,
                hosts,
                installed: true,
                built_in: false,
                available: None,
                error,
            }
        })
        .collect();

    // The built-in source stands in until a working extension replaces it.
    if !rows.iter().any(|r| r.id == BUILT_IN && r.error.is_none()) {
        rows.insert(
            0,
            ExtensionInfo {
                id: BUILT_IN.into(),
                name: "Nyaa".into(),
                version: String::new(),
                hosts: vec!["nyaa.si".into()],
                enabled: !state.disabled.contains(BUILT_IN),
                installed: false,
                built_in: true,
                available: None,
                error: None,
            },
        );
    }

    for entry in catalog {
        let manifest = &entry.manifest;
        let mut found = false;
        for row in rows.iter_mut().filter(|r| r.id == manifest.id) {
            found = true;
            // A broken install is repaired by installing the same version.
            if !row.installed || row.error.is_some() || newer(&manifest.version, &row.version) {
                row.available = Some(manifest.version.clone());
            }
        }
        if !found {
            rows.push(ExtensionInfo {
                id: manifest.id.clone(),
                name: manifest.name.clone(),
                version: String::new(),
                hosts: manifest.allowed_hosts.clone(),
                enabled: false,
                installed: false,
                built_in: false,
                available: Some(manifest.version.clone()),
                error: None,
            });
        }
    }
    rows
}
