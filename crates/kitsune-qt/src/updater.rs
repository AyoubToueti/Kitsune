//! Platform-specific installation of a downloaded update.
//!
//! The core crate decides *whether* an update exists and downloads it. This
//! module owns the part that touches the installation itself: replacing an
//! AppImage and relaunching it, or handing the NSIS installer to a detached
//! helper on Windows so the app can exit first.
//!
//! A `.deb`/`.rpm` install is deliberately unsupported here: those files are
//! owned by the package manager, and silently replacing them would desync
//! `dpkg`/`rpm`. The UI sends those readers to the release page instead.

use std::path::{Path, PathBuf};
#[cfg(windows)]
use std::process::Command;

use anyhow::{bail, Context, Result};
use kitsune_core::update::{DownloadedUpdate, InstallKind};

use crate::platcompat;

/// The helper embedded from the packaging tree. Keeping it as a real file
/// makes it reviewable and lets PowerShell parse it in a normal editor; the
/// binary carries a copy so the release does not need a loose script.
#[cfg(windows)]
const WINDOWS_HELPER: &str = include_str!("../packaging/windows/apply-update.ps1");

/// Apply `download`, then quit. On success this normally does not return to a
/// live window: the platform helper either relaunches or quits the event loop.
pub fn install(download: &DownloadedUpdate) -> Result<()> {
    match download.install_kind {
        InstallKind::AppImage => install_appimage(&download.path),
        InstallKind::WindowsInstaller => install_windows(&download.path),
        InstallKind::PackageManaged | InstallKind::Unknown => {
            bail!(
                "this installation must be updated through its package manager or the release page"
            )
        }
    }
}

/// Replace the AppImage the process was launched from and relaunch it.
fn install_appimage(download: &Path) -> Result<()> {
    let appimage = std::env::var_os("APPIMAGE")
        .map(PathBuf::from)
        .filter(|path| !path.as_os_str().is_empty())
        .context("APPIMAGE is not set, so there is no AppImage to replace")?;

    install_appimage_at(&appimage, download, platcompat::restart_app_at)
}

/// The filesystem half of `install_appimage`, with the path and relaunch
/// function injected so tests can run it without an actual AppImage launch.
fn install_appimage_at(
    appimage: &Path,
    download: &Path,
    restart: impl Fn(&str) -> bool,
) -> Result<()> {
    let dir = appimage
        .parent()
        .context("the AppImage path has no parent directory")?;
    let file_name = appimage
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("Kitsune.AppImage");

    let staged = dir.join(format!(".{file_name}.update"));
    let backup = dir.join(format!(".{file_name}.old"));

    // Copy rather than rename: the download lives under the system temp dir,
    // which is often a different filesystem from the AppImage's directory.
    std::fs::copy(download, &staged).with_context(|| {
        format!(
            "could not write the update beside the AppImage at {}",
            staged.display()
        )
    })?;

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&staged, std::fs::Permissions::from_mode(0o755))
            .context("could not make the new AppImage executable")?;
    }

    // Keep the old file until the relaunch succeeds. `rename` over an existing
    // file is atomic on Linux, but the two-step below is what allows a
    // rollback if the new process cannot be started at all.
    let _ = std::fs::remove_file(&backup);
    if let Err(err) = std::fs::rename(appimage, &backup) {
        let _ = std::fs::remove_file(&staged);
        return Err(err).with_context(|| {
            format!(
                "could not move the old AppImage aside at {}",
                appimage.display()
            )
        });
    }

    if let Err(err) = std::fs::rename(&staged, appimage) {
        let _ = std::fs::rename(&backup, appimage);
        let _ = std::fs::remove_file(&staged);
        return Err(err).with_context(|| {
            format!(
                "could not put the new AppImage in place at {}",
                appimage.display()
            )
        });
    }

    let path = appimage.to_string_lossy().to_string();
    if !restart(&path) {
        // The new file is verified, but the launch failed. Restore the old
        // one so the reader is not left with an app that no longer starts.
        let _ = std::fs::remove_file(appimage);
        let _ = std::fs::rename(&backup, appimage);
        bail!("could not relaunch {path}; the previous AppImage was restored");
    }

    Ok(())
}

/// Spawn a detached PowerShell helper that waits for this process to exit,
/// runs the installer with `/S`, and reopens the app.
#[cfg(windows)]
fn install_windows(installer: &Path) -> Result<()> {
    use std::os::windows::process::CommandExt;

    const DETACHED_PROCESS: u32 = 0x0000_0008;
    const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;

    let app_exe = std::env::current_exe().context("could not find the running executable")?;
    let dir = std::env::temp_dir().join("kitsune-updates");
    std::fs::create_dir_all(&dir).with_context(|| format!("could not create {}", dir.display()))?;
    let helper = dir.join("apply-update.ps1");
    std::fs::write(&helper, WINDOWS_HELPER)
        .with_context(|| format!("could not write {}", helper.display()))?;

    let status = Command::new("powershell.exe")
        .args([
            "-NoProfile",
            "-ExecutionPolicy",
            "Bypass",
            "-WindowStyle",
            "Hidden",
            "-File",
        ])
        .arg(&helper)
        .arg("-ParentPid")
        .arg(std::process::id().to_string())
        .arg("-Installer")
        .arg(installer)
        .arg("-AppExe")
        .arg(&app_exe)
        .creation_flags(DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP)
        .spawn()
        .context("could not start the update helper")?;

    // `spawn` only proves the helper started. The script itself waits for this
    // PID, so quitting now is what lets it replace files.
    let _ = status;
    platcompat::quit_app();
    Ok(())
}

#[cfg(not(windows))]
fn install_windows(_installer: &Path) -> Result<()> {
    bail!("Windows installers are not supported on this platform")
}

#[cfg(all(test, unix))]
mod tests {
    use std::cell::Cell;
    use std::os::unix::fs::PermissionsExt;

    use super::*;

    fn downloaded(path: PathBuf, install_kind: InstallKind) -> DownloadedUpdate {
        DownloadedUpdate {
            version: "9.9.9".to_string(),
            asset_name: "Kitsune.AppImage".to_string(),
            install_kind,
            path,
        }
    }

    #[test]
    fn appimage_install_replaces_the_file_and_restarts() {
        let dir = tempfile::tempdir().unwrap();
        let appimage = dir.path().join("Kitsune.AppImage");
        let download = dir.path().join("download.AppImage");
        std::fs::write(&appimage, b"old build").unwrap();
        std::fs::write(&download, b"new build").unwrap();

        let expected = appimage.to_string_lossy().into_owned();
        let launched = Cell::new(None);
        install_appimage_at(&appimage, &download, |path| {
            launched.set(Some(path.to_string()));
            true
        })
        .unwrap();

        assert_eq!(launched.take().as_deref(), Some(expected.as_str()));
        assert_eq!(std::fs::read(&appimage).unwrap(), b"new build");
        assert_eq!(
            std::fs::metadata(&appimage).unwrap().permissions().mode() & 0o777,
            0o755
        );
        assert!(!dir.path().join(".Kitsune.AppImage.update").exists());
        assert_eq!(
            std::fs::read(dir.path().join(".Kitsune.AppImage.old")).unwrap(),
            b"old build"
        );
        assert_eq!(std::fs::read(&download).unwrap(), b"new build");
    }

    #[test]
    fn appimage_install_restores_the_old_file_when_relaunch_fails() {
        let dir = tempfile::tempdir().unwrap();
        let appimage = dir.path().join("Kitsune.AppImage");
        let download = dir.path().join("download.AppImage");
        std::fs::write(&appimage, b"old build").unwrap();
        std::fs::write(&download, b"new build").unwrap();

        let err = install_appimage_at(&appimage, &download, |_| false).unwrap_err();

        assert!(err.to_string().contains("previous AppImage was restored"));
        assert_eq!(std::fs::read(&appimage).unwrap(), b"old build");
        assert!(!dir.path().join(".Kitsune.AppImage.update").exists());
        assert!(!dir.path().join(".Kitsune.AppImage.old").exists());
    }

    #[test]
    fn install_refuses_package_managed_and_unknown_builds() {
        for install_kind in [InstallKind::PackageManaged, InstallKind::Unknown] {
            let update = downloaded(PathBuf::from("/tmp/Kitsune"), install_kind);
            let err = install(&update).unwrap_err();
            assert!(err.to_string().contains("package manager"));
        }
    }
}
