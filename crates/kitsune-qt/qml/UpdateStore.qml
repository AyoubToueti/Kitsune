// Shared update state.
//
// The banner and the Settings card both show the same check/download, so this
// singleton owns the state and forwards the backend's update signals. Keeping
// it here also means a startup check that finds nothing newer stays silent:
// there is no per-page "up to date" noise.
pragma Singleton
import QtQuick

// An `Item` so the `Connections` block below has a default property, matching
// the other stores.
Item {
    id: store

    // The Backend, set once by the window.
    property var backend: null

    // The version this binary was built from.
    property string currentVersion: ""

    // A manual or startup check is in flight.
    property bool checking: false
    // The newest release, as the `UpdateInfo` JSON object, or null.
    property var available: null
    // The reader chose "Later" for this session.
    property bool dismissed: false
    // A download is running.
    property bool downloading: false
    // `{ downloaded, total, percent }` while downloading.
    property var progress: null
    // The verified file is ready to install.
    property bool downloaded: false
    // A manual check found nothing newer.
    property bool upToDate: false
    // The last failure, cleared when a new action starts.
    property string error: ""

    function setBackend(b) {
        backend = b
        if (b) currentVersion = b.appVersion()
    }

    /// Startup path: the backend applies the 24-hour throttle and stays quiet
    /// on failure.
    function autoCheck() {
        if (!backend) return
        // No spinner: the backend may skip this entirely (disabled or checked
        // within 24h) and would never send a signal to clear one.
        error = ""
        backend.checkForUpdates(true)
    }

    /// Settings path: always talks to GitHub and always reports the outcome.
    function check() {
        if (!backend) return
        checking = true
        upToDate = false
        error = ""
        dismissed = false
        backend.checkForUpdates(false)
    }

    function download() {
        if (!backend || downloading) return
        downloading = true
        downloaded = false
        progress = null
        error = ""
        backend.downloadUpdate()
    }

    function install() {
        if (!backend || !downloaded) return
        error = ""
        backend.installUpdate()
    }

    function openPage() {
        if (available && available.pageUrl && available.pageUrl.length > 0)
            Qt.openUrlExternally(available.pageUrl)
    }

    function dismiss() {
        dismissed = true
    }

    /// Whether this installation can replace itself. `.deb`/`.rpm` and dev
    /// builds only get the release page.
    function canSelfInstall() {
        if (!available || !available.asset) return false
        return available.installKind === "appImage"
            || available.installKind === "windowsInstaller"
    }

    function percent() {
        return progress ? Math.max(0, Math.min(100, progress.percent)) : 0
    }

    function downloadedText() {
        if (!progress) return ""
        let text = formatBytes(progress.downloaded) + " / " + formatBytes(progress.total)
        if (progress.bytesPerSecond > 0)
            text += " · " + formatBytes(progress.bytesPerSecond) + "/s"
        return text
    }

    function formatBytes(bytes) {
        if (!bytes || bytes <= 0) return "0 B"
        const units = ["B", "KiB", "MiB", "GiB"]
        let value = bytes
        let unit = 0
        while (value >= 1024 && unit < units.length - 1) {
            value /= 1024
            unit++
        }
        return (unit === 0 ? Math.round(value) : value.toFixed(1)) + " " + units[unit]
    }

    function statusText() {
        if (error.length > 0) return error
        if (checking) return "Checking for updates…"
        if (upToDate) return "Kitsune is up to date."
        if (available) {
            if (downloaded) return "Update " + available.version + " is verified and ready."
            if (downloading) return "Downloading " + available.version + "…"
            return "Kitsune " + available.version + " is available."
        }
        return ""
    }

    Connections {
        target: store.backend

        function onUpdateAvailable(json) {
            const info = JSON.parse(json)
            if (!info) return
            store.available = info
            store.checking = false
            store.downloading = false
            store.downloaded = false
            store.progress = null
            store.upToDate = false
            store.error = ""
            store.dismissed = false
        }

        function onUpdateUpToDate(current) {
            store.checking = false
            store.available = null
            store.downloaded = false
            store.progress = null
            store.upToDate = true
            store.error = ""
        }

        function onUpdateCheckFailed(message) {
            store.checking = false
            store.error = message
        }

        function onUpdateDownloadProgress(json) {
            const p = JSON.parse(json)
            if (!p) return
            store.progress = p
            store.downloading = true
        }

        function onUpdateDownloaded(json) {
            const info = JSON.parse(json)
            store.downloading = false
            store.downloaded = true
            store.progress = null
            store.error = ""
            if (info && info.version && store.available)
                store.available.version = info.version
        }

        function onUpdateDownloadFailed(message) {
            store.downloading = false
            store.progress = null
            store.error = message
        }

        function onUpdateInstallFailed(message) {
            store.error = message
        }
    }
}
