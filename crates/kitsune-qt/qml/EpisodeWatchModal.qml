import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import QtQuick.Dialogs
import QtQuick.Effects
import QtQuick.Window
import com.kitsune.app

Popup {
    id: modal

    property int animeId: 0
    property int malId: 0
    property int episodeNumber: 0
    property int absoluteEpisode: 0
    /// The id's NAMESPACE ("anilist" / "kitsu"). Passed in by `openFor`, so a
    /// detail lookup asks the source that issued this id rather than assuming
    /// AniList.
    property string animeProvider: "anilist"
    property var titles: []
    property var backend: null
    property string episodeThumbnail: ""
    property string animeBanner: ""
    property string animeTitle: ""
    property bool autoPlay: false

    // ClearLogo shown by the episode loading screen (Stremio-style splash).
    // Resolved separately from playback so a slow or missing logo never delays
    // an episode; the plain title is the fallback.
    property int animeAnilistId: 0
    property string clearLogoUrl: ""
    property bool clearLogoReady: false
    property bool clearLogoFailed: false
    property bool clearLogoPending: false
    property int clearLogoRequestedFor: 0
    readonly property bool clearLogoVisible: DisplayPreferences.clearLogos
        && modal.clearLogoUrl !== "" && modal.clearLogoReady
    readonly property bool clearLogoWaiting: DisplayPreferences.clearLogos
        && modal.animeAnilistId > 0 && !modal.clearLogoVisible
        && (modal.clearLogoPending
            || (modal.clearLogoUrl !== "" && !modal.clearLogoFailed))

    property string stage: "releases"
    property var releases: []
    property bool searching: false
    // Whether a search has COMPLETED for this open.
    //
    // The empty state is deliberately not shown until it is true. Before the
    // first search `releases` is empty and `searching` is briefly false, which
    // painted the sleeping fox and a Retry button before anything had been
    // asked. "Nothing yet" and "nothing found" are different states.
    property bool searched: false
    property string error: ""

    property string releaseMode: "episodes"
    property string releaseQuery: ""
    // "" shows every source.
    property string sourceFilter: ""
    // Sources that did not answer the current search.
    property var failedSources: []
    property var resolutionFilter: []
    property var badges: ({})

    // --- Release sorting --------------------------------------------------
    property string releaseSortKey: "match"
    property bool releaseSortDesc: true
    property bool probing: false

    // Which open (and which search within that open) a reply belongs to.
    // Bumped in `openFor` and at the top of `search`; the backend echoes it on
    // every release/probe signal, and a mismatch means the answer is stale --
    // the previous episode's list must never paint into this open.
    property int searchGeneration: 0
    readonly property string searchTag: String(searchGeneration)

    property string releaseTitle: ""
    property string releaseMagnet: ""

    // --- Resume -----------------------------------------------------------
    readonly property string resumeBehavior: modal.appSettings.resumeBehavior || "ask"
    property var pendingResume: null
    property bool resumePromptOpen: false
    property real resumeSeekTarget: -1
    property bool resumeHandled: false
    // True only for an explicit episode open/resume. Selecting a file from a
    // season pack, Next Ep and EOF auto-advance start a fresh episode and
    // must not replay a saved position or show the continue prompt.
    property bool resumeEligible: false
    property bool resumeLast: false
    property int resumeFileIdx: -1
    // True while a cached resume is loading its known file directly in the
    // player stage, so the release picker and pack-file list never flash in
    // between.
    property bool directResume: false
    // Set only when the episode grid resolved this episode to a file inside a
    // cached pack release. Consumed by `onOpened`; any failure falls back to
    // the normal release search instead of surfacing a cache error.
    property var pendingCachedSource: null
    property bool cachedEpisodeOpen: false
    // True from the moment the next episode/file is chosen until mpv reports
    // it loaded. Controls and the HUD read 0/0 while this is set, and the
    // recording timer is paused, so the previous episode's position can never
    // leak into the new episode's display or saved progress.
    property bool episodeLoading: false
    // True for the short moment between mpv reporting the file loaded and the
    // loading splash handing over to the video: the logo comes up to full
    // colour during it, like Stremio's connection confirmation.
    property bool episodeLoadReady: false
    // How much of the splash ClearLogo is filled in (left to right) as the
    // episode's loading stages complete: dark at 0, fully lit and glowing at 1.
    property real episodeLoadFill: 0

    // True once this episode's stream URL (or local path) is known.
    property bool streamResolved: false
    // Seconds in a row with nothing useful arriving. Time spent loading does
    // not count on its own: a big episode on a healthy swarm is not a problem.
    property int stalledSeconds: 0
    // MiB/s. Below this the release is unlikely to keep up with playback.
    readonly property real stallSpeed: 0.2
    // The file list of a magnet can be slow to arrive, so wait longer for it.
    readonly property bool loadingSlow:
        modal.stalledSeconds >= (modal.torrentId < 0 ? 30 : 20)
    readonly property string slowHint: {
        if (modal.torrentId < 0) return "This release is not responding."
        const p = modal.progress
        if (!p || !p.peersLive) return "No peers are sending this release."
        return "This release is downloading very slowly."
    }
    onTorrentIdChanged: modal.stalledSeconds = 0

    // True while waiting is expected, or the data is already coming in.
    function loadingHealthy() {
        if (modal.nextAdvancePending) return true   // still searching
        if (modal.torrentId < 0) return false       // waiting for the release
        const p = modal.progress
        if (!p) return false
        return p.state === "initializing" || p.finished
            || modal.fileFraction() >= 1 || p.downloadMbps >= modal.stallSpeed
    }

    Timer {
        interval: 1000
        repeat: true
        running: modal.stage === "play" && modal.episodeLoading
            && !modal.episodeLoadReady && !modal.localPlayback
        onTriggered: modal.stalledSeconds =
            modal.loadingHealthy() ? 0 : modal.stalledSeconds + 1
    }

    // Keep the fill moving between milestones. It slows as it goes and never
    // passes 92%; only `onFileLoaded` completes it.
    Timer {
        interval: 100
        repeat: true
        running: modal.stage === "play" && modal.episodeLoading
            && !modal.episodeLoadReady && !episodeLoadFillAnim.running
        onTriggered: modal.episodeLoadFill +=
            Math.max(0, 0.92 - modal.episodeLoadFill) * 0.012
    }

    function loadingStageText() {
        if (modal.episodeLoadReady) return "Ready"
        if (modal.localPlayback) return "Opening file"
        if (modal.nextAdvancePending) return "Finding the next episode"
        const p = modal.progress
        if (p && p.state === "initializing") return "Checking files"
        if (modal.streamResolved)
            return p && !p.finished && !p.peersLive ? "Finding peers" : "Buffering"
        if (modal.torrentId >= 0 && modal.chosenIdx >= 0) return "Opening stream"
        return "Opening release"
    }

    function loadingStatusText() {
        const parts = [modal.loadingStageText()]
        const p = modal.progress
        if (!modal.localPlayback && modal.torrentId >= 0 && p) {
            if (p.downloadMbps > 0) parts.push(p.downloadMbps.toFixed(1) + " MiB/s")
            const peers = p.peersLive || 0
            if (peers > 0) parts.push(peers + (peers === 1 ? " peer" : " peers"))
        }
        return parts.join(" \u00b7 ")
    }

    // --- Torrent add requests ----------------------------------------------
    //
    // Adds are async and can finish out of order. Each reply carries its
    // source (magnet or path), so one the reader backed out of is dropped.
    property string pendingAddSource: ""
    property var abandonedAdds: []

    function abandonAdd() {
        if (modal.pendingAddSource === "") return
        modal.abandonedAdds = modal.abandonedAdds.concat([modal.pendingAddSource])
        modal.pendingAddSource = ""
    }

    function requestAdd(source, isFile) {
        modal.abandonAdd()
        modal.pendingAddSource = String(source)
        if (isFile) modal.backend.addTorrentFile(source)
        else modal.backend.addMagnet(source)
    }

    function forgetAbandonedAdd(source) {
        const at = modal.abandonedAdds.indexOf(source)
        if (at < 0) return false
        const next = modal.abandonedAdds.slice()
        next.splice(at, 1)
        modal.abandonedAdds = next
        return true
    }

    // The way out of the loading screen.
    function leaveLoading() {
        if (modal.localPlayback) {
            modal.backToDownloads()
            return
        }
        modal.resumeLast = false
        modal.directResume = false
        modal.cachedEpisodeOpen = false
        modal.pendingCachedSource = null
        modal.backToReleases()
        if (modal.releases.length > 0) return
        if (modal.titles.length > 0) modal.search()
        else modal.searching = true   // `onAnimeReady` starts the search
    }

    onEpisodeLoadingChanged: {
        stalledSeconds = 0
        splashReadyTimer.stop()
        splashGraceTimer.stop()
        episodeLoadReady = false
        if (modal.episodeLoading) modal.resetEpisodeLoadFill()
    }

    // End-of-episode prompt/auto-next state.
    readonly property bool autoPlayNext: modal.appSettings.autoPlayNext !== false
    // Whether Next Ep picks the release that most closely resembles the one
    // playing. When off (or when no reliable match exists), next-episode
    // advancement falls back to the normal release list.
    readonly property bool autoPickSimilarNextRelease:
        modal.appSettings.autoPickSimilarNextRelease !== false
    // Background prefetch / automatic pick for the next episode across
    // releases. `nextReleaseTag` is echoed by the backend so replies from an
    // abandoned episode, file or closed modal are ignored.
    property string nextReleaseState: "idle" // idle | searching | ready | unavailable
    property var nextRelease: null
    property string nextReleaseTag: ""
    property int nextReleaseGeneration: 0
    property bool nextReleaseRequested: false
    // True after Next Ep / auto-next asked to move on while an in-flight
    // similar-release search is still running.
    property bool nextAdvancePending: false
    // True while the chosen next release is resolving its torrent/files.
    property bool nextReleaseOpening: false
    property bool nextEpisodeDismissed: false
    // Set when mpv reports EOF so the card stays available for a manual
    // Continue even if mpv clears position/duration while sitting idle.
    property bool episodeEnded: false
    // Episode catalogue keyed by anime-page episode number, used to fill the
    // next-episode card with the same title/image the anime page shows.
    property var episodeCatalogue: ({})
    property string episodeCatalogueKey: ""
    property bool episodeCatalogueRequested: false
    // Work-level facts for deciding whether another episode exists. Cleared
    // on every open/close so one work's length cannot hide another work's Next
    // button. The episode catalogue contributes its own aired count.
    property int animeEpisodeCount: 0
    property int animeAiredEpisodes: 0
    property string animeStatus: ""
    property var animeNextAiring: null
    property int episodeCatalogueAired: 0
    property var episodeCatalogueInfo: []
    // Highest aired episode number from the same shared episode rules the
    // Detail page uses. 0 means the metadata is unknown, so Next stays
    // available rather than guessing the work has ended.
    property int lastAvailableEpisode: 0

    function resetClearLogo() {
        modal.animeAnilistId = 0
        modal.clearLogoUrl = ""
        modal.clearLogoReady = false
        modal.clearLogoFailed = false
        modal.clearLogoPending = false
        modal.clearLogoRequestedFor = 0
    }

    function loadClearLogo() {
        if (!modal.backend || !DisplayPreferences.clearLogos) return
        const id = modal.animeAnilistId
        if (id <= 0) return
        if (modal.clearLogoRequestedFor === id) return
        modal.clearLogoRequestedFor = id
        modal.clearLogoPending = true
        modal.backend.getClearLogo(id)
    }

    function setAnimeAnilistId(id) {
        const next = (typeof id === "number" && id > 0) ? id : 0
        if (next === modal.animeAnilistId) return
        modal.clearLogoReady = false
        modal.clearLogoFailed = false
        modal.clearLogoPending = false
        modal.clearLogoUrl = ""
        modal.animeAnilistId = next
        modal.clearLogoRequestedFor = 0
        modal.loadClearLogo()
    }

    // The stream has loaded; hand over to the video once the ClearLogo has
    // settled (or its grace window runs out). Called both by the timer and by
    // the logo resolver so a late-arriving logo is still shown.
    function logoResolvedForSplash() {
        if (modal.stage !== "play" || !modal.episodeLoadReady) return
        if (modal.episodeLoading) {
            splashReadyTimer.restart()
            splashGraceTimer.restart()
        }
    }

    function resetEpisodeLoadFill() {
        episodeLoadFillAnim.stop()
        modal.episodeLoadFill = 0
    }

    // Advance the splash fill to a loading milestone. Monotonic within one
    // episode so a later step never makes the lit part shrink.
    function advanceEpisodeLoadFill(target, duration) {
        const next = Math.max(0, Math.min(1, target))
        if (next <= modal.episodeLoadFill) return
        episodeLoadFillAnim.stop()
        episodeLoadFillAnim.from = modal.episodeLoadFill
        episodeLoadFillAnim.to = next
        episodeLoadFillAnim.duration = duration !== undefined ? duration : 360
        episodeLoadFillAnim.start()
    }

    function fmtTime(seconds) {
        if (!seconds || seconds <= 0 || !isFinite(seconds)) return "00:00"
        const s = Math.floor(seconds % 60)
        const m = Math.floor((seconds / 60) % 60)
        const h = Math.floor(seconds / 3600)
        const ss = s < 10 ? "0" + s : "" + s
        const mm = m < 10 ? "0" + m : "" + m
        return (h > 0 ? h + ":" + mm : mm) + ":" + ss
    }

    // Which pair the top-left HUD pill shows. An unknown value (older or
    // newer settings file) degrades to the historical elapsed / total.
    function validTimecodeFormat(value) {
        return (value === "remaining" || value === "elapsed_remaining")
            ? value : "elapsed"
    }

    // Label of the top-left HUD pill, in the format chosen in Player settings.
    // Reads `position`/`duration` here so the Text binding tracks them.
    function timecodeText() {
        const casting = bottomControls && bottomControls.castViewActive
        if (modal.episodeLoading && !casting)
            return fmtTime(0) + "  /  " + fmtTime(0)
        const item = playerLoader.item
        const position = casting ? bottomControls.pos() : (item ? (item.position || 0) : 0)
        const duration = casting ? bottomControls.dur() : (item ? (item.duration || 0) : 0)
        const remaining = Math.max(duration - position, 0)
        // A leading minus makes "remaining" unmistakable against "elapsed";
        // at exactly zero there is nothing left, so no sign is shown.
        const remainingText = remaining > 0
            ? "-" + fmtTime(remaining) : fmtTime(remaining)
        if (timecodeFormat === "remaining")
            return remainingText + "  /  " + fmtTime(duration)
        if (timecodeFormat === "elapsed_remaining")
            return fmtTime(position) + "  /  " + remainingText
        return fmtTime(position) + "  /  " + fmtTime(duration)
    }

    function requestResume() {
        if (!modal.resumeEligible) return
        if (modal.backend) modal.backend.getWatchPositions()
    }

    readonly property int resumeRewind: {
        const v = modal.appSettings.resumeRewindSeconds
        return (v === undefined || v === null) ? 20 : Math.max(0, Math.round(v))
    }

    function resumeTarget(pos) {
        const at = (pos && pos.positionSeconds) ? pos.positionSeconds : 0
        return Math.max(0, at - modal.resumeRewind)
    }

    function applyResume(pos) {
        if (!pos || !pos.positionSeconds || pos.positionSeconds < 5) {
            modal.pendingResume = null
            return
        }
        modal.pendingResume = pos
        const behavior = modal.resumeBehavior
        if (behavior === "fresh") {
            modal.pendingResume = null
        } else if (behavior === "seek") {
            modal.resumeSeekTarget = modal.resumeTarget(pos)
        } else {
            modal.resumePromptOpen = true
        }
    }

    // Smoothly sweeps the logo-fill boundary between loading milestones.
    NumberAnimation {
        id: episodeLoadFillAnim
        target: modal
        property: "episodeLoadFill"
        duration: 360
        easing.type: Easing.OutCubic
    }

    // Let the fully lit ClearLogo read for a beat before the video takes over.
    // If the logo lookup is still in flight the grace timer caps how long the
    // splash may hold the already-loaded video.
    Timer {
        id: splashReadyTimer
        interval: 520
        onTriggered: {
            if (modal.stage !== "play" || !modal.episodeLoadReady) return
            if (modal.clearLogoWaiting) return
            modal.episodeLoading = false
        }
    }

    Timer {
        id: splashGraceTimer
        interval: 1400
        onTriggered: {
            if (modal.stage === "play" && modal.episodeLoadReady)
                modal.episodeLoading = false
        }
    }

    Timer {
        id: resumeApply
        interval: 400
        repeat: true
        running: modal.resumeSeekTarget >= 0 && !modal.episodeLoading
        onTriggered: {
            const p = playerLoader.item
            if (!p || modal.episodeLoading) return
            if ((p.duration || 0) > 0) {
                p.command(["seek", String(modal.resumeSeekTarget), "absolute"])
                modal.resumeSeekTarget = -1
                resumeApply.stop()
            }
        }
    }

    Timer {
        id: reloadApply
        interval: 400
        repeat: true
        running: modal.reloadSeekTarget >= 0
        onTriggered: {
            const p = playerLoader.item
            if (!p) return
            if ((p.duration || 0) > 0) {
                p.command(["seek", String(modal.reloadSeekTarget), "absolute"])
                modal.reloadSeekTarget = -1
                reloadApply.stop()
            }
        }
    }

    property int torrentId: -1
    // Local playback reuses the torrent file list and player stage, but every
    // row is a completed download and no torrent/peer UI is shown.
    property bool localPlayback: false

    // --- dead-stream auto-recovery ----------------------------------------
    //
    // A streaming file can die mid-playback (the HTTP body errors out). When
    // that happened the modal used to sit on a black frame forever. mpv now
    // reports END_FILE with reason "error"; the stream is reloaded at the
    // last playhead instead. Attempts are capped so a genuinely broken URL
    // cannot spin into an endless reload loop.
    property real lastPlayhead: 0
    property int reloadAttempts: 0
    property real reloadSeekTarget: -1
    readonly property int reloadAttemptsMax: 3
    property var files: []
    property int chosenIdx: -1
    property string playingUrl: ""

    property var progress: null
    property bool paused: false
    property bool settingsOpen: false

    // The engine's failure message while the stream is up, from the stats
    // poll (TorrentProgress.error). librqbit fatals on unrecoverable write
    // errors -- a full disk being the usual one -- and after that every
    // stream request returns HTTP 500, so reloading cannot help: the modal
    // shows this instead of burning the reload budget.
    readonly property string engineError: {
        if (progress === null || progress.error === undefined) return ""
        return progress.error || ""
    }
    // True when that failure names the disk (wording varies by OS).
    readonly property bool engineErrorDiskFull:
        /(no space left|not enough space|disk full|enospc)/i.test(engineError)

    // Set when the backend had to stream from RAM because the disk was too
    // full. Cleared on open and on close so a later play starts clean.
    property bool ramFallback: false

    // Slide-over drawer that lists every file of a multi-file release.
    property bool filesDrawerOpen: false
    property string fileFilter: ""

    // Natural order key: pad every number so "2" sorts before "10". The
    // torrent's own order is arbitrary (episode 01 can sit after 23).
    function naturalNameKey(name) {
        return String(name || "").toLowerCase().replace(/\d+/g, function (d) {
            return ("0000000000" + d).slice(-10)
        })
    }

    function isPlayableFile(file) {
        if (!file) return false
        if (file.playable !== undefined && file.playable !== null)
            return file.playable === true
        return /\.(mkv|mp4|avi|webm|mov|m4v)$/i.test(String(file.name || ""))
    }

    function episodeOfFile(file) {
        if (!file) return 0
        const n = Number(file.episode)
        if (!isFinite(n) || n <= 0) return 0
        return Math.round(n)
    }

    function fileByIdx(idx) {
        for (let i = 0; i < modal.files.length; i++) {
            if (modal.files[i].idx === idx) return modal.files[i]
        }
        return null
    }

    // Playable files in episode order. Known episode numbers come first and
    // ascending; files whose names carried no number (extras, NCEDs) sort
    // after them in natural filename order. Subtitle/cover rows are dropped.
    function orderedPlayableFiles() {
        const rows = modal.files.filter(function (f) {
            return modal.isPlayableFile(f)
        })
        rows.sort(function (a, b) {
            const ea = modal.episodeOfFile(a)
            const eb = modal.episodeOfFile(b)
            if (ea > 0 && eb > 0 && ea !== eb) return ea - eb
            if (ea > 0 && eb === 0) return -1
            if (ea === 0 && eb > 0) return 1
            const ka = modal.naturalNameKey(a.name)
            const kb = modal.naturalNameKey(b.name)
            if (ka < kb) return -1
            if (ka > kb) return 1
            return (Number(a.idx) || 0) - (Number(b.idx) || 0)
        })
        return rows
    }

    // The playable episode `delta` steps from the one playing, or null.
    // Numbered episodes only chain to other numbered episodes, so finishing
    // the last episode never auto-plays an NCED or a preview extra.
    function adjacentEpisodeFile(delta) {
        const rows = modal.orderedPlayableFiles()
        let pos = -1
        for (let i = 0; i < rows.length; i++) {
            if (rows[i].idx === modal.chosenIdx) { pos = i; break }
        }
        if (pos < 0) return null
        const currentEp = modal.episodeOfFile(rows[pos])
        if (currentEp > 0) {
            for (let i = pos + delta; i >= 0 && i < rows.length; i += delta) {
                const ep = modal.episodeOfFile(rows[i])
                if (ep <= 0) continue
                if ((delta > 0 && ep > currentEp) || (delta < 0 && ep < currentEp))
                    return rows[i]
            }
            return null
        }
        return rows[pos + delta] || null
    }

    readonly property var nextEpisodeFile: modal.adjacentEpisodeFile(1)
    readonly property var previousEpisodeFile: modal.adjacentEpisodeFile(-1)
    // Whether the work has another aired episode after the current one. When
    // the work's length is known, the next number must not run past the last
    // aired episode (a finished show, or the latest aired episode of a
    // releasing one).
    readonly property bool nextEpisodeExistsForAnime: {
        const next = modal.nextEpisodeNumber()
        const last = modal.lastAvailableEpisode
        if (next <= 0) return false
        if (last <= 0) return true
        return next <= last
    }
    // A single-film release has no adjacent file inside its torrent; Next Ep
    // still applies when the next episode exists and we can search other
    // releases for it. Same-pack advancement always wins. Local downloads
    // keep the same-pack only rule.
    readonly property bool hasNextEpisode: modal.nextEpisodeFile !== null
        || (!modal.localPlayback && modal.episodeNumber > 0
            && modal.nextEpisodeExistsForAnime)
    readonly property string nextEpisodeLabel: {
        const f = modal.nextEpisodeFile
        if (!f) {
            const ep = modal.nextEpisodeNumber()
            return ep > 0 ? "Episode " + ep : ""
        }
        const ep = modal.nextEpisodeNumber()
        return ep > 0 ? "Episode " + ep : (f.name || "")
    }

    function episodeKey() {
        return String(modal.animeProvider || "anilist") + ":"
            + String(modal.animeId || 0)
    }

    property string animeSynopsis: ""
    // The combined drawer lists episodes, each with the file that would play
    // for it; this switches it to the plain file list.
    property bool drawerFilesOnly: false
    readonly property bool drawerShowsFiles:
        drawerFilesOnly || episodeNumber <= 0

    // The file behind an episode row, or null. Mirrors `playEpisode`.
    function fileForEpisode(n) {
        if (modal.localPlayback) {
            for (const f of modal.files) {
                if (modal.episodeOfFile(f) === n) return f
            }
            return null
        }
        const chosen = modal.fileByIdx(modal.chosenIdx)
        if (n === modal.episodeNumber) return chosen
        const current = modal.episodeOfFile(chosen)
        if (modal.torrentId < 0 || current <= 0 || modal.episodeNumber <= 0)
            return null
        const wanted = current + (n - modal.episodeNumber)
        for (const f of modal.orderedPlayableFiles()) {
            if (modal.episodeOfFile(f) === wanted) return f
        }
        return null
    }

    function toggleDrawer() {
        modal.filesDrawerOpen = !modal.filesDrawerOpen
    }

    // --- Drawer auto-scroll ------------------------------------------------

    property bool drawerScrollPending: false
    property int drawerScrollTries: 0

    Timer {
        id: drawerScrollTimer
        interval: 50
        repeat: true
        onTriggered: modal.flushDrawerScroll()
    }

    // Row of the playing episode inside episodeList(), or -1. Searching by
    // number (instead of assuming number-1) keeps local downloads correct:
    // their list only contains files that exist, so rows are not contiguous.
    function episodeDrawerRow() {
        const rows = modal.episodeList()
        for (let i = 0; i < rows.length; i++) {
            if (rows[i].number === modal.episodeNumber) return i
        }
        return -1
    }

    function requestDrawerScroll() {
        if (!modal.filesDrawerOpen) return
        modal.drawerScrollPending = true
        modal.drawerScrollTries = 0
        drawerScrollTimer.restart()
        Qt.callLater(modal.flushDrawerScroll)
    }

    function flushDrawerScroll() {
        if (!modal.drawerScrollPending || !modal.filesDrawerOpen) {
            drawerScrollTimer.stop()
            return
        }
        const view = modal.drawerShowsFiles ? fileList : episodeView
        // Wait for rows AND laid-out geometry; the timer keeps retrying.
        if (!view || view.count <= 0 || view.height <= 0) return
        // The reader grabbed the list: never yank it back.
        if (view.flicking || view.dragging) {
            modal.drawerScrollPending = false
            drawerScrollTimer.stop()
            return
        }
        const row = modal.drawerShowsFiles
            ? modal.chosenFileRow() : modal.episodeDrawerRow()
        if (row >= 0)
            view.positionViewAtIndex(Math.min(row, view.count - 1), ListView.Center)
        modal.drawerScrollTries += 1
        if (modal.drawerScrollTries >= 3 || row < 0) {
            modal.drawerScrollPending = false
            drawerScrollTimer.stop()
        }
    }

    onFilesDrawerOpenChanged: modal.requestDrawerScroll()
    onDrawerShowsFilesChanged: modal.requestDrawerScroll()
    onEpisodeNumberChanged: if (modal.filesDrawerOpen) modal.requestDrawerScroll()
    onChosenIdxChanged: if (modal.filesDrawerOpen) modal.requestDrawerScroll()

    // Rows for the episode drawer.
    function episodeList() {
        const rows = []
        if (modal.localPlayback) {
            const seen = ({})
            for (const f of modal.orderedPlayableFiles()) {
                const n = modal.episodeOfFile(f)
                if (n <= 0 || seen[n]) continue
                seen[n] = true
                const known = modal.episodeCatalogue[String(n)]
                rows.push({
                    "number": n,
                    "title": known ? modal.cleanEpisodeTitle(known.title, n) : "",
                    "thumbnail": known ? known.thumbnail : ""
                })
            }
            return rows
        }
        const known = modal.lastAvailableEpisode > 0
            ? modal.lastAvailableEpisode : modal.animeEpisodeCount
        const count = Math.max(known, modal.episodeNumber)
        for (let n = 1; n <= count; n++) {
            const entry = modal.episodeCatalogue[String(n)]
            rows.push({
                "number": n,
                "title": entry ? modal.cleanEpisodeTitle(entry.title, n) : "",
                "thumbnail": entry ? entry.thumbnail : ""
            })
        }
        return rows
    }

    // Jump to any episode: from this pack or download list when it is there,
    // otherwise through the normal release list.
    function playEpisode(n) {
        modal.filesDrawerOpen = false
        if (n === modal.episodeNumber) return
        if (modal.localPlayback) {
            for (let i = 0; i < modal.files.length; i++) {
                if (modal.episodeOfFile(modal.files[i]) === n) {
                    modal.resumeEligible = false
                    modal.playLocal(i)
                    return
                }
            }
            return
        }
        const current = modal.episodeOfFile(modal.fileByIdx(modal.chosenIdx))
        if (modal.torrentId >= 0 && current > 0 && modal.episodeNumber > 0) {
            const wanted = current + (n - modal.episodeNumber)
            for (const f of modal.orderedPlayableFiles()) {
                if (modal.episodeOfFile(f) === wanted) {
                    modal.resumeEligible = false
                    modal.play(f.idx)
                    return
                }
            }
        }
        const shift = modal.offset()
        modal.finishCurrentEpisode()
        modal.episodeNumber = n
        modal.absoluteEpisode = n + shift
        modal.showNextEpisodeSearch()
    }

    function topSubtitle() {
        if (modal.episodeNumber <= 0) return modal.chosenFileName()
        let text = "Episode " + modal.episodeNumber
        if (modal.animeEpisodeCount >= modal.episodeNumber)
            text += " of " + modal.animeEpisodeCount
        const title = modal.currentEpisodeTitle()
        return title.length > 0 ? text + " \u00b7 " + title : text
    }

    function streamPillText() {
        const p = modal.progress
        if (modal.localPlayback || modal.torrentId < 0 || !p) return "Video details"
        if (modal.fileFraction() >= 1) return "Downloaded"
        const peers = p.peersLive || 0
        return (p.downloadMbps || 0).toFixed(1) + " MiB/s \u00b7 " + peers
            + (peers === 1 ? " peer" : " peers")
    }

    function streamPillColor() {
        const p = modal.progress
        if (modal.localPlayback || modal.fileFraction() >= 1) return Theme.healthGreen
        if (!p) return Theme.healthRed
        if (p.downloadMbps >= 1) return Theme.healthGreen
        return p.downloadMbps >= modal.stallSpeed ? Theme.healthYellow : Theme.healthRed
    }

    function langName(code) {
        const c = String(code || "").toLowerCase()
        const names = {
            "en": "English", "eng": "English",
            "ja": "Japanese", "jpn": "Japanese",
            "ar": "Arabic", "ara": "Arabic",
            "fr": "French", "fre": "French", "fra": "French",
            "de": "German", "ger": "German", "deu": "German",
            "es": "Spanish", "spa": "Spanish",
            "it": "Italian", "ita": "Italian",
            "pt": "Portuguese", "por": "Portuguese",
            "ru": "Russian", "rus": "Russian",
            "ko": "Korean", "kor": "Korean",
            "zh": "Chinese", "chi": "Chinese", "zho": "Chinese",
            "hi": "Hindi", "hin": "Hindi",
            "id": "Indonesian", "ind": "Indonesian",
            "ms": "Malay", "msa": "Malay", "may": "Malay",
            "th": "Thai", "tha": "Thai",
            "vi": "Vietnamese", "vie": "Vietnamese",
            "tr": "Turkish", "tur": "Turkish",
            "pl": "Polish", "pol": "Polish",
            "nl": "Dutch", "dut": "Dutch", "nld": "Dutch",
            "sv": "Swedish", "swe": "Swedish",
            "fi": "Finnish", "fin": "Finnish",
            "no": "Norwegian", "nor": "Norwegian",
            "da": "Danish", "dan": "Danish",
            "cs": "Czech", "ces": "Czech", "cze": "Czech",
            "hu": "Hungarian", "hun": "Hungarian",
            "ro": "Romanian", "ron": "Romanian", "rum": "Romanian",
            "uk": "Ukrainian", "ukr": "Ukrainian",
            "he": "Hebrew", "heb": "Hebrew",
            "und": "Undetermined"
        }
        return names[c] || String(code || "")
    }

    function friendlyCodec(codec, desc) {
        const c = String(codec || "").toLowerCase()
        const labels = {
            "ass": "ASS",
            "ssa": "SSA",
            "subrip": "SubRip",
            "srt": "SubRip",
            "webvtt": "WebVTT",
            "vtt": "WebVTT",
            "hdmv_pgs_subtitle": "PGS",
            "pgs": "PGS",
            "pgssub": "PGS",
            "dvd_subtitle": "DVD",
            "dvdsub": "DVD",
            "dvb_subtitle": "DVB",
            "dvbsub": "DVB",
            "mov_text": "TX3G",
            "tx3g": "TX3G",
            "text": "Text",
            "eia_608": "CEA-608",
            "arib_caption": "ARIB",
            "h264": "H.264",
            "avc": "H.264",
            "hevc": "HEVC",
            "h265": "HEVC",
            "av1": "AV1",
            "vp9": "VP9",
            "vp8": "VP8",
            "mpeg2video": "MPEG-2",
            "mpeg4": "MPEG-4",
            "aac": "AAC",
            "ac3": "AC-3",
            "eac3": "E-AC-3",
            "dts": "DTS",
            "truehd": "TrueHD",
            "flac": "FLAC",
            "opus": "Opus",
            "vorbis": "Vorbis",
            "mp3": "MP3",
            "pcm_s16le": "PCM",
            "pcm_s24le": "PCM"
        }
        if (labels[c]) return labels[c]
        if (validValue(desc)) return String(desc)
        return validValue(codec) ? String(codec) : ""
    }

    function friendlyColor(v) {
        if (!validValue(v)) return ""
        const key = String(v).toLowerCase()
        const names = {
            "bt.601": "BT.601",
            "bt.601-525": "BT.601 (525)",
            "bt.601-625": "BT.601 (625)",
            "bt.709": "BT.709",
            "bt.2020": "BT.2020",
            "bt.2020-ncl": "BT.2020 (NCL)",
            "bt.2020-cl": "BT.2020 (CL)",
            "bt.2100-pq": "BT.2100 PQ (HDR10)",
            "bt.2100-hlg": "BT.2100 HLG",
            "bt.470m": "BT.470M",
            "bt.1886": "BT.1886",
            "smpte-240m": "SMPTE 240M",
            "smpte170m": "SMPTE 170M",
            "smpte240m": "SMPTE 240M",
            "smpte428": "SMPTE 428",
            "smpte431": "SMPTE 431",
            "smpte432": "SMPTE 432",
            "smpte2084": "PQ (HDR10)",
            "arib-std-b67": "HLG",
            "pq": "PQ (HDR10)",
            "hlg": "HLG",
            "st428": "ST 428",
            "srgb": "sRGB",
            "linear": "Linear",
            "gamma1.8": "Gamma 1.8",
            "gamma2.0": "Gamma 2.0",
            "gamma2.2": "Gamma 2.2",
            "gamma2.4": "Gamma 2.4",
            "gamma2.6": "Gamma 2.6",
            "gamma2.8": "Gamma 2.8",
            "dci-p3": "DCI-P3",
            "display-p3": "Display P3",
            "dolbyvision": "Dolby Vision",
            "limited": "Limited",
            "full": "Full",
            "tv": "Limited (TV)",
            "pc": "Full (PC)",
            "rgb": "RGB",
            "xyz": "XYZ",
            "ycgco": "YCGCO",
            "film-c": "Film C",
            "film": "Film"
        }
        return names[key] || String(v)
    }

    function friendlyContainer(v) {
        if (!validValue(v)) return ""
        const f = String(v).toLowerCase()
        if (f === "mkv" || f.indexOf("matroska") >= 0)
            return "Matroska (MKV)"
        if (f === "webm") return "WebM"
        if (f.indexOf("mp4") >= 0 || f.indexOf("mov") >= 0)
            return "MP4 / MOV"
        if (f.indexOf("mpegts") >= 0) return "MPEG-TS"
        if (f.indexOf("avi") >= 0) return "AVI"
        if (f.indexOf("flv") >= 0) return "FLV"
        if (f.indexOf("ogg") >= 0) return "Ogg"
        return String(v)
    }

    function fmtBitrate(v) {
        if (!validValue(v)) return ""
        const n = Number(v)
        if (!isFinite(n) || n <= 0) return ""
        if (n >= 1000000) return String(Math.round(n / 100000) / 10) + " Mb/s"
        if (n >= 1000) return Math.round(n / 1000) + " kb/s"
        return Math.round(n) + " b/s"
    }

    function fmtSampleRate(v) {
        if (!validValue(v)) return ""
        const n = Number(v)
        if (!isFinite(n) || n <= 0) return ""
        if (n >= 1000) return String(Math.round(n / 100) / 10) + " kHz"
        return Math.round(n) + " Hz"
    }

    function fmtFps(v) {
        if (!validValue(v)) return ""
        const n = Number(v)
        if (!isFinite(n) || n <= 0) return ""
        return String(Math.round(n * 1000) / 1000) + " fps"
    }

    function fmtSize(v) {
        if (!validValue(v)) return ""
        const n = Number(v)
        if (!isFinite(n) || n <= 0) return ""
        const units = ["B", "KB", "MB", "GB", "TB"]
        let value = n
        let unit = 0
        while (value >= 1024 && unit < units.length - 1) {
            value /= 1024
            unit++
        }
        return value.toFixed(unit === 0 ? 0 : (value < 10 ? 2 : 1))
            + " " + units[unit]
    }

    function fmtDuration(v) {
        if (!validValue(v)) return ""
        const n = Number(v)
        if (!isFinite(n) || n <= 0) return ""
        return modal.fmtTime(n)
    }

    function fmtChannels() {
        const count = Number(modal.rawProp("audio-params/channel-count"))
        const human = modal.rawProp("audio-params/hr-channels")
        const layout = modal.rawProp("audio-params/channels")
        let layoutText = ""
        if (validValue(human)) layoutText = String(human)
        else if (validValue(layout)) layoutText = String(layout)
        if (isFinite(count) && count > 0) {
            if (layoutText.length > 0) return count + " ch \u00b7 " + layoutText
            if (count === 1) return "1 ch \u00b7 Mono"
            if (count === 2) return "2 ch \u00b7 Stereo"
            if (count === 6) return "6 ch \u00b7 5.1"
            if (count === 8) return "8 ch \u00b7 7.1"
            return count + " ch"
        }
        return layoutText
    }

    function currentTrackCodec(kind) {
        return friendlyCodec(prop("current-tracks/" + kind + "/codec"),
            prop("current-tracks/" + kind + "/codec-desc"))
    }

    function currentTrackProfile(kind) {
        const v = rawProp("current-tracks/" + kind + "/codec-profile")
        return validValue(v) ? String(v) : ""
    }

    function trackRows(kind) {
        const out = []
        if (!playerLoader.item || !playerLoader.item.getProperty) return out
        const count = Number(rawProp("track-list/count")) || 0
        for (let i = 0; i < count; i++) {
            const base = "track-list/" + i + "/"
            if (String(rawProp(base + "type") || "") !== kind) continue
            out.push({
                id: Number(rawProp(base + "id")) || 0,
                codec: String(rawProp(base + "codec") || ""),
                codecDesc: String(rawProp(base + "codec-desc") || ""),
                lang: String(rawProp(base + "lang") || ""),
                title: String(rawProp(base + "title") || ""),
                default: rawProp(base + "default") === true,
                forced: rawProp(base + "forced") === true,
                external: rawProp(base + "external") === true,
                selected: rawProp(base + "selected") === true
            })
        }
        return out
    }

    function selectedTrackIn(tracks) {
        for (let i = 0; i < tracks.length; i++) {
            if (tracks[i].selected) return tracks[i]
        }
        return null
    }

    function trackIdentity(t, fallback) {
        if (!t) return ""
        const parts = []
        const lang = t.lang ? langName(t.lang) : ""
        if (lang) parts.push(lang)
        if (t.title && t.title.toLowerCase() !== lang.toLowerCase())
            parts.push(t.title)
        if (parts.length === 0) parts.push((fallback || "Track") + " " + t.id)
        return parts.join(" \u00b7 ")
    }

    function trackDescription(t, includeSelected, fallback) {
        const parts = [trackIdentity(t, fallback)]
        const codec = friendlyCodec(t.codec, t.codecDesc)
        if (codec) parts.push(codec)
        const flags = []
        if (includeSelected && t.selected) flags.push("Selected")
        if (t.default) flags.push("Default")
        if (t.forced) flags.push("Forced")
        if (t.external) flags.push("External")
        if (flags.length > 0) parts.push(flags.join(", "))
        return parts.join(" \u00b7 ")
    }

    function detailSections() {
        const _tick = modal.infoTick
        const sections = []

        const streamRows = []
        const p = modal.progress
        if (!modal.localPlayback && modal.torrentId >= 0 && p) {
            streamRows.push({ k: "Download", v: (p.downloadMbps || 0).toFixed(1) + " MiB/s" })
            streamRows.push({ k: "Upload", v: (p.uploadMbps || 0).toFixed(1) + " MiB/s" })
            streamRows.push({ k: "Peers", v: String(p.peersLive || 0) })
            streamRows.push({ k: "Cached ahead",
                v: bottomControls.fmtCacheAhead(bottomControls.cacheAheadSeconds()) })
            const disk = bottomControls.cachedInfo()
            if (disk) streamRows.push({ k: "On disk",
                v: bottomControls.fmtBytes(disk.done) + " / "
                    + bottomControls.fmtBytes(disk.total) })
            const ram = p.ramBuffer
            if (ram) streamRows.push({ k: "RAM buffer",
                v: bottomControls.fmtMib(ram.storedBytes) + " / "
                    + bottomControls.fmtMib(ram.limitBytes) + " MiB" })
        }
        const fileName = modal.chosenFileName()
        if (validValue(fileName)) streamRows.push({ k: "File", v: fileName })
        const size = modal.fmtSize(modal.rawProp("file-size"))
        if (size) streamRows.push({ k: "Size", v: size })
        const container = modal.friendlyContainer(modal.prop("file-format"))
        if (container) streamRows.push({ k: "Container", v: container })
        const duration = modal.fmtDuration(modal.rawProp("duration"))
        if (duration) streamRows.push({ k: "Duration", v: duration })
        if (streamRows.length > 0)
            sections.push({ title: "Stream", rows: streamRows })

        const videoRows = []
        const resolution = modal.videoSize()
        if (validValue(resolution))
            videoRows.push({ k: "Resolution", v: resolution })
        const containerFps = modal.fmtFps(modal.rawProp("container-fps"))
        if (containerFps)
            videoRows.push({ k: "Container FPS", v: containerFps })
        const measuredFps = modal.fmtFps(modal.rawProp("estimated-vf-fps"))
        if (measuredFps)
            videoRows.push({ k: "Measured FPS", v: measuredFps })
        const videoCodec = modal.currentTrackCodec("video")
        if (videoCodec)
            videoRows.push({ k: "Video codec", v: videoCodec })
        const videoProfile = modal.currentTrackProfile("video")
        if (videoProfile)
            videoRows.push({ k: "Video profile", v: videoProfile })
        const pixelFormat = modal.rawProp("video-params/pixelformat")
        if (validValue(pixelFormat))
            videoRows.push({ k: "Pixel format", v: String(pixelFormat) })
        const videoBitrate = modal.fmtBitrate(modal.rawProp("video-bitrate"))
        if (videoBitrate)
            videoRows.push({ k: "Video bitrate", v: videoBitrate })
        const primaries = modal.friendlyColor(modal.rawProp("video-params/primaries"))
        if (primaries)
            videoRows.push({ k: "Primaries", v: primaries })
        const transfer = modal.friendlyColor(modal.rawProp("video-params/gamma"))
        if (transfer)
            videoRows.push({ k: "Transfer", v: transfer })
        const matrix = modal.friendlyColor(modal.rawProp("video-params/colormatrix"))
        if (matrix)
            videoRows.push({ k: "Color matrix", v: matrix })
        const range = modal.friendlyColor(modal.rawProp("video-params/colorlevels"))
        if (range)
            videoRows.push({ k: "Color range", v: range })
        const rotation = Number(modal.rawProp("video-params/rotate"))
        if (isFinite(rotation) && rotation !== 0)
            videoRows.push({ k: "Rotation", v: Math.round(rotation) + "\u00b0" })
        const hwdecRaw = modal.rawProp("hwdec-current")
        if (validValue(hwdecRaw)) {
            const hw = String(hwdecRaw).toLowerCase() === "no"
                ? "Software" : String(hwdecRaw)
            videoRows.push({ k: "HW decoding", v: hw })
        }
        if (videoRows.length > 0)
            sections.push({ title: "Video", rows: videoRows })

        const audioTracks = modal.trackRows("audio")
        const selectedAudio = modal.selectedTrackIn(audioTracks)
        const audioRows = []
        if (selectedAudio)
            audioRows.push({ k: "Track", v: modal.trackIdentity(selectedAudio, "Audio") })
        const audioCodec = modal.currentTrackCodec("audio")
        if (audioCodec)
            audioRows.push({ k: "Audio codec", v: audioCodec })
        const audioProfile = modal.currentTrackProfile("audio")
        if (audioProfile)
            audioRows.push({ k: "Audio profile", v: audioProfile })
        const channels = modal.fmtChannels()
        if (channels)
            audioRows.push({ k: "Channels", v: channels })
        const sampleRate = modal.fmtSampleRate(modal.rawProp("audio-params/samplerate"))
        if (sampleRate)
            audioRows.push({ k: "Sample rate", v: sampleRate })
        const audioBitrate = modal.fmtBitrate(modal.rawProp("audio-bitrate"))
        if (audioBitrate)
            audioRows.push({ k: "Audio bitrate", v: audioBitrate })
        if (audioTracks.length > 1) {
            for (let i = 0; i < audioTracks.length; i++) {
                audioRows.push({ k: "Audio " + (i + 1),
                    v: modal.trackDescription(audioTracks[i], true, "Audio") })
            }
        }
        if (audioRows.length > 0)
            sections.push({ title: "Audio", rows: audioRows })

        const subTracks = modal.trackRows("sub")
        const selectedSub = modal.selectedTrackIn(subTracks)
        const subRows = []
        if (selectedSub) {
            subRows.push({ k: "Selected",
                v: modal.trackDescription(selectedSub, false, "Subtitle") })
        } else {
            subRows.push({ k: "Selected",
                v: subTracks.length > 0
                    ? "Off \u00b7 " + subTracks.length
                        + (subTracks.length === 1
                            ? " track available" : " tracks available")
                    : "None" })
        }
        const subBitrate = modal.fmtBitrate(modal.rawProp("sub-bitrate"))
        if (subBitrate)
            subRows.push({ k: "Subtitle bitrate", v: subBitrate })
        if (subTracks.length > 0 && (subTracks.length > 1 || !selectedSub)) {
            for (let j = 0; j < subTracks.length; j++) {
                subRows.push({ k: "Track " + (j + 1),
                    v: modal.trackDescription(subTracks[j], true, "Subtitle") })
            }
        }
        sections.push({ title: "Subtitles", rows: subRows })

        return sections
    }

    // Refresh the info popup through a stable ListModel. Live values (speed,
    // cache, bitrate, ...) are updated in place so the Repeater keeps its
    // delegates and the Flickable does not jump back to the top every second.
    // Only a structural change (file/track list) rebuilds the rows.
    function refreshInfoDetails() {
        if (!modal.infoOpen) return
        const sections = modal.detailSections()
        const flat = []
        for (let si = 0; si < sections.length; si++) {
            const sec = sections[si]
            flat.push({
                entryKind: "header",
                entryTitle: sec.title,
                entryKey: "",
                entryValue: "",
                entryTop: si > 0
            })
            for (let ri = 0; ri < sec.rows.length; ri++) {
                const row = sec.rows[ri]
                flat.push({
                    entryKind: "row",
                    entryTitle: "",
                    entryKey: row.k,
                    entryValue: row.v,
                    entryTop: false
                })
            }
        }

        let sameShape = flat.length === infoModel.count
        if (sameShape) {
            for (let i = 0; i < flat.length; i++) {
                const m = infoModel.get(i)
                if (!m || m.entryKind !== flat[i].entryKind
                        || m.entryTitle !== flat[i].entryTitle
                        || m.entryKey !== flat[i].entryKey
                        || m.entryTop !== flat[i].entryTop) {
                    sameShape = false
                    break
                }
            }
        }

        if (!sameShape) {
            const oldY = infoScroll.contentY
            infoModel.clear()
            for (let k = 0; k < flat.length; k++) infoModel.append(flat[k])
            Qt.callLater(function () {
                const maxY = Math.max(0, infoScroll.contentHeight - infoScroll.height)
                infoScroll.contentY = Math.max(0, Math.min(oldY, maxY))
            })
            return
        }

        for (let j = 0; j < flat.length; j++) {
            if (flat[j].entryKind !== "row") continue
            if (infoModel.get(j).entryValue !== flat[j].entryValue)
                infoModel.setProperty(j, "entryValue", flat[j].entryValue)
        }
    }

    // Wheel scrolling with a rubber-band overscroll at the top/bottom. The
    // WheelHandler owns the event so Flickable's unaccepted at-bounds wheel
    // events can never fall through to the video's volume handler.
    function scrollWithOverscroll(view, wheel) {
        const dy = wheel.pixelDelta.y !== 0
            ? wheel.pixelDelta.y
            : wheel.angleDelta.y * 0.5
        if (dy === 0) {
            wheel.accepted = true
            return
        }

        const maxY = Math.max(0, view.contentHeight - view.height)
        if (maxY <= 0) {
            view.cancelFlick()
            view.contentY = 0
            wheel.accepted = true
            return
        }

        const delta = -dy
        const current = view.contentY
        const limit = Math.min(72, Math.max(24, view.height * 0.16))
        let next = current + delta

        if (current < 0) {
            if (delta > 0) next = Math.min(maxY, current + delta)
            else next = Math.max(-limit, current + delta * 0.35)
        } else if (current > maxY) {
            if (delta < 0) next = Math.max(0, current + delta)
            else next = Math.min(maxY + limit, current + delta * 0.35)
        } else if (next < 0) {
            next = Math.max(-limit, next * 0.5)
        } else if (next > maxY) {
            next = Math.min(maxY + limit, maxY + (next - maxY) * 0.5)
        }

        view.cancelFlick()
        view.contentY = next
        overscrollSettle.view = view
        overscrollSettle.restart()
        wheel.accepted = true
    }

    function frameStep(command) {
        if (bottomControls.castViewActive || !playerLoader.item) return
        playerLoader.item.command([command])
    }

    function chapterStep(delta) {
        if (bottomControls.castViewActive || !playerLoader.item) return
        playerLoader.item.command(["add", "chapter", String(delta)])
        modal.seekPeek()
    }

    function clearAnimeAvailability() {
        modal.animeSynopsis = ""
        modal.animeEpisodeCount = 0
        modal.animeAiredEpisodes = 0
        modal.animeStatus = ""
        modal.animeNextAiring = null
        modal.episodeCatalogueAired = 0
        modal.episodeCatalogueInfo = []
        modal.lastAvailableEpisode = 0
    }

    function applyAnimeFacts(parsed) {
        if (!parsed) return
        const count = Number(parsed.episodeCount)
        const aired = Number(parsed.airedEpisodes)
        modal.animeEpisodeCount = isFinite(count) && count > 0 ? Math.round(count) : 0
        modal.animeAiredEpisodes = isFinite(aired) && aired > 0 ? Math.round(aired) : 0
        modal.animeStatus = String(parsed.status || "")
        modal.animeNextAiring = parsed.nextAiring || null
        modal.animeSynopsis = String(parsed.description || "")
            .replace(/<br\s*\/?>/gi, " ").replace(/<[^>]*>/g, "")
            .replace(/\s+/g, " ").trim()
        modal.rebuildLastAvailableEpisode()
    }

    // Reuse DetailCache's anime payload for the usual Detail -> Play path so
    // the finale never flashes a Next button before getAnime answers.
    function seedAnimeFacts() {
        if (modal.animeId <= 0) return
        const cached = DetailCache.anime(modal.episodeKey())
        if (cached === "") return
        let parsed = null
        try { parsed = JSON.parse(cached) } catch (e) { parsed = null }
        if (!parsed || Number(parsed.id) !== Number(modal.animeId)
                || (parsed.provider || "anilist") !== (modal.animeProvider || "anilist"))
            return
        if (modal.animeTitle.length === 0) {
            const t = parsed.title || {}
            modal.animeTitle = t.userPreferred || t.english || t.romaji || ""
        }
        if (modal.episodeThumbnail.length === 0)
            modal.episodeThumbnail = parsed.coverImage || ""
        if (modal.animeBanner.length === 0)
            modal.animeBanner = parsed.bannerImage || parsed.coverImage || ""
        const cachedAnilist = (typeof parsed.idAnilist === "number" && parsed.idAnilist > 0)
            ? parsed.idAnilist
            : ((parsed.provider || "anilist") === "anilist" ? parsed.id : 0)
        if (cachedAnilist > 0) modal.setAnimeAnilistId(cachedAnilist)
        modal.applyAnimeFacts(parsed)
    }

    // Run the work facts through the shared core episode rules, exactly like
    // DetailPage.rebuildEpisodes(), and keep the highest aired episode number.
    // Upcoming entries carry `airingAt` and are not playable, so they do not
    // count as a next episode.
    function rebuildLastAvailableEpisode() {
        let last = 0
        if (modal.backend) {
            let list = []
            try {
                const aired = modal.episodeCatalogueAired > 0
                    ? modal.episodeCatalogueAired
                    : modal.animeAiredEpisodes
                const json = modal.backend.buildEpisodes(
                    modal.animeEpisodeCount || 0,
                    modal.animeStatus || "",
                    modal.episodeThumbnail || "",
                    JSON.stringify({
                        info: modal.episodeCatalogueInfo || [],
                        aired: aired,
                        nextAiring: modal.animeNextAiring || null
                    }))
                list = JSON.parse(json) || []
            } catch (e) {
                list = []
            }
            for (let i = 0; i < list.length; i++) {
                const entry = list[i]
                if (!entry || (entry.airingAt !== undefined && entry.airingAt !== null))
                    continue
                const n = Number(entry.number)
                if (isFinite(n) && n > last) last = Math.round(n)
            }
        }
        modal.lastAvailableEpisode = last
        modal.dropNextPlanIfUnavailable()
    }

    function dropNextPlanIfUnavailable() {
        const next = modal.nextEpisodeNumber()
        const hasNext = modal.nextEpisodeFile !== null
            || (!modal.localPlayback && modal.episodeNumber > 0
                && (modal.lastAvailableEpisode <= 0 || next <= modal.lastAvailableEpisode))
        if (hasNext) return
        const wasAdvancing = modal.nextAdvancePending
        if (modal.nextReleaseState !== "idle" || modal.nextAdvancePending) {
            modal.clearNextReleasePlan()
            if (wasAdvancing && modal.episodeLoading) modal.episodeLoading = false
        }
    }

    function adoptEpisodeCatalogue(json) {
        let payload = null
        try { payload = JSON.parse(json) } catch (e) { payload = null }
        const info = (payload && Array.isArray(payload.info)) ? payload.info : []
        const map = ({})
        for (let i = 0; i < info.length; i++) {
            const entry = info[i]
            if (!entry || entry.number === undefined || entry.number === null)
                continue
            map[String(entry.number)] = {
                "title": entry.title || "",
                "thumbnail": entry.thumbnail || ""
            }
        }
        modal.episodeCatalogue = map
        modal.episodeCatalogueKey = modal.episodeKey()
        modal.episodeCatalogueRequested = false
        modal.episodeCatalogueInfo = info
        modal.episodeCatalogueAired = Number(payload && payload.aired) || 0
        modal.rebuildLastAvailableEpisode()
    }

    // Ask for the episode catalogue only once per open, reusing DetailPage's
    // cache so the usual Detail -> Play path makes no extra request.
    function ensureEpisodeCatalogue() {
        if (!modal.backend || modal.animeId <= 0) return
        const key = modal.episodeKey()
        if (modal.episodeCatalogueKey === key) return
        if (modal.episodeCatalogueRequested) return
        const cached = DetailCache.episodes(key)
        if (cached !== "") {
            modal.adoptEpisodeCatalogue(cached)
            return
        }
        modal.episodeCatalogueRequested = true
        modal.backend.getEpisodes(modal.animeId, modal.animeProvider)
    }

    // The anime-page episode number of the next file. Mirrors
    // `applySelectedEpisode`: a file-number delta preserves an absolute
    // numbering offset, so the prompt and catalogue lookup stay in the same
    // numbering as the Detail page.
    function nextEpisodeNumber() {
        const nextFile = modal.nextEpisodeFile
        if (nextFile) {
            const nextParsed = modal.episodeOfFile(nextFile)
            const currentFile = modal.fileByIdx(modal.chosenIdx)
            const currentParsed = modal.episodeOfFile(currentFile)
            if (currentParsed > 0 && nextParsed > 0)
                return Math.max(1, modal.episodeNumber + (nextParsed - currentParsed))
            if (modal.episodeNumber > 0) return modal.episodeNumber + 1
            return nextParsed
        }
        if (!modal.localPlayback && modal.episodeNumber > 0)
            return modal.episodeNumber + 1
        return 0
    }

    // Absolute/work-wide episode number for the next episode, preserving the
    // same offset the current episode carries.
    function nextAbsoluteEpisode() {
        const next = modal.nextEpisodeNumber()
        return next > 0 ? next + modal.offset() : 0
    }

    function cleanEpisodeTitle(title, number) {
        let t = String(title || "").trim()
        if (t === "") return ""
        const prefix = new RegExp(
            "^ep(?:isode)?\\.?\\s*" + number + "\\b[\\s:\\-\\u2013\\u2014]*", "i")
        return t.replace(prefix, "").trim()
    }

    // The current episode's title from the catalogue, with generic "Episode N"
    // placeholders stripped to empty so the header can fall back to the number.
    function currentEpisodeTitle() {
        const number = modal.episodeNumber
        if (!(number > 0)) return ""
        const entry = modal.episodeCatalogue[String(number)]
        return entry ? modal.cleanEpisodeTitle(entry.title, number) : ""
    }

    // Top-of-popup heading: the work's name plus the current episode title, or
    // the episode number when no title is available. It never falls back to
    // the chosen release/file name.
    readonly property string playerHeading: {
        const anime = modal.animeTitle || ""
        const ep = modal.episodeNumber
        const title = modal.currentEpisodeTitle()
        if (title.length > 0)
            return anime.length > 0 ? anime + " \u2014 " + title : title
        if (ep > 0 && anime.length > 0)
            return anime + " \u2014 Episode " + ep
        if (anime.length > 0) return anime
        if (modal.releaseMode === "packs") return "Season packs"
        return ep > 0 ? "Episode " + ep : ""
    }

    function nextEpisodeTitle() {
        const number = modal.nextEpisodeNumber()
        const entry = modal.episodeCatalogue[String(number)]
        let title = entry ? modal.cleanEpisodeTitle(entry.title, number) : ""
        if (title.length === 0) title = modal.animeTitle || ""
        return title
    }

    function nextEpisodeThumbnail() {
        const number = modal.nextEpisodeNumber()
        const entry = modal.episodeCatalogue[String(number)]
        if (entry && entry.thumbnail) return entry.thumbnail
        return modal.episodeThumbnail || modal.animeBanner || ""
    }

    // Whole words only: a bare "ed" also matched "Opening Credits".
    readonly property var openingChapterPattern: /\b(op\d*|opening)\b/i
    readonly property var endingChapterPattern:
        /\b(ed\d*|ending|outro)\b|\b(end|ending|closing) credits\b|^credits$/i

    // Start time of the chapter currently playing, when it is the ending/ED.
    function endingChapterStart(p) {
        if (!p) return -1
        const chapters = p.chapterList
        if (!chapters || chapters.length === undefined || chapters.length === 0)
            return -1
        const pos = p.position || 0
        let current = null
        for (let i = 0; i < chapters.length; i++) {
            const ch = chapters[i]
            if (!ch) continue
            const time = Number(ch.time)
            if (!isFinite(time)) continue
            if (time <= pos) current = ch
            else break
        }
        if (!current || !current.title) return -1
        if (!modal.endingChapterPattern.test(String(current.title))) return -1
        const start = Number(current.time)
        return isFinite(start) ? start : -1
    }

    // The card appears at the start of the ending chapter when one is
    // detected, otherwise in the last 30 seconds (shorter for short files).
    function nextPromptWindowStart() {
        const p = playerLoader.item
        if (!p || modal.episodeLoading) return -1
        const dur = p.duration || 0
        if (dur <= 0) return -1
        const edStart = modal.endingChapterStart(p)
        if (edStart >= 0 && edStart < dur) return edStart
        const lead = Math.min(30, Math.max(3, dur * 0.15))
        return Math.max(0, dur - lead)
    }

    function nextPromptActive() {
        if (modal.stage !== "play" || modal.episodeLoading
                || modal.nextEpisodeDismissed) return false
        if (!modal.hasNextEpisode) return false
        if (bottomControls && bottomControls.castActive) return false
        if (modal.episodeEnded) return true
        const p = playerLoader.item
        if (!p) return false
        const dur = p.duration || 0
        if (dur <= 0) return false
        const start = modal.nextPromptWindowStart()
        if (start < 0) return false
        return (p.position || 0) >= start
    }

    function nextPromptRemaining() {
        if (modal.episodeEnded) return 0
        const p = playerLoader.item
        if (!p) return 0
        return Math.max(0, (p.duration || 0) - (p.position || 0))
    }

    function nextPromptProgress() {
        if (modal.episodeEnded) return 0
        const p = playerLoader.item
        if (!p) return 0
        const dur = p.duration || 0
        const start = modal.nextPromptWindowStart()
        if (dur <= 0 || start < 0) return 0
        const span = Math.max(0.001, dur - start)
        return Math.max(0, Math.min(1,
            (dur - (p.position || 0)) / span))
    }

    function continueToNextEpisode() {
        if (modal.episodeLoading || !modal.hasNextEpisode) return
        modal.advanceEpisode(1)
    }

    function cancelNextEpisodePrompt() {
        modal.nextEpisodeDismissed = true
        // Dismissing the prompt also abandons any background prefetch; a
        // manual Next Ep later still works and runs the search live.
        modal.clearNextReleasePlan()
    }

    function fileDisplayLabel(file) {
        if (!file) return ""
        if (modal.localPlayback) return file.episodeLabel || file.name || ""
        const ep = modal.episodeOfFile(file)
        const name = file.name || ""
        if (ep > 0)
            return name.length > 0 ? "Episode " + ep + "  \u00b7  " + name
                                   : "Episode " + ep
        return name
    }

    function visibleFiles() {
        const needle = modal.fileFilter.trim().toLowerCase()
        const rows = modal.files.filter(function (f) {
            if (needle === "") return true
            const label = String(f.episodeLabel || "") + " "
                + String(f.episode || "") + " " + String(f.name || "")
            return label.toLowerCase().indexOf(needle) >= 0
        })
        return rows.sort(function (a, b) {
            const ea = modal.episodeOfFile(a)
            const eb = modal.episodeOfFile(b)
            if (ea > 0 && eb > 0 && ea !== eb) return ea - eb
            if (ea > 0 && eb === 0) return -1
            if (ea === 0 && eb > 0) return 1
            const ka = modal.naturalNameKey(a.name)
            const kb = modal.naturalNameKey(b.name)
            return ka < kb ? -1 : (ka > kb ? 1 : 0)
        })
    }

    // Row of the playing file inside `visibleFiles()`, or -1.
    function chosenFileRow() {
        const rows = modal.visibleFiles()
        for (let i = 0; i < rows.length; i++) {
            if (rows[i].idx === modal.chosenIdx) return i
        }
        return -1
    }

    function chosenFileName() {
        for (let i = 0; i < modal.files.length; i++) {
            const f = modal.files[i]
            if (f.idx === modal.chosenIdx)
                return modal.localPlayback ? (f.episodeLabel || f.name || "") : (f.name || "")
        }
        return ""
    }

    // Alpha mask that reveals its target left to right, with a soft edge.
    component TopButton: Rectangle {
        id: topButton
        property string label: ""
        property bool showDot: false
        property color dot: "transparent"
        signal clicked()

        implicitWidth: topButtonRow.implicitWidth + 20
        implicitHeight: 30
        radius: 8
        color: topButtonMouse.containsMouse ? "#26ffffff" : "transparent"

        Row {
            id: topButtonRow
            anchors.centerIn: parent
            spacing: 6
            Rectangle {
                visible: topButton.showDot
                anchors.verticalCenter: parent.verticalCenter
                width: 8
                height: 8
                radius: 4
                color: topButton.dot
            }
            Text {
                text: topButton.label
                color: "white"
                font.pixelSize: 11
                font.bold: true
            }
        }
        MouseArea {
            id: topButtonMouse
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: topButton.clicked()
        }
    }

    component BusyRing: Item {
        id: busyRing
        property bool spinning: false
        width: 44
        height: 44

        Rectangle {
            anchors.fill: parent
            radius: 22
            color: "transparent"
            border.width: 3
            border.color: "#40ffffff"
        }
        // A dot travelling round the ring.
        Item {
            anchors.fill: parent
            Rectangle {
                anchors.horizontalCenter: parent.horizontalCenter
                y: -2
                width: 7
                height: 7
                radius: 4
                color: Theme.accent
            }
            RotationAnimation on rotation {
                from: 0
                to: 360
                duration: 900
                loops: Animation.Infinite
                running: busyRing.spinning
            }
        }
    }

    component SoftWipeMask: Item {
        id: wipeMask
        property real fill: 0
        visible: false
        layer.enabled: true

        Rectangle {
            id: wipe
            readonly property real feather: wipeMask.width * 0.12
            width: wipeMask.width + feather
            height: wipeMask.height
            x: (wipeMask.fill - 1) * width
            gradient: Gradient {
                orientation: Gradient.Horizontal
                GradientStop { position: 0.0; color: "white" }
                GradientStop {
                    position: 1 - wipe.feather / wipe.width
                    color: "white"
                }
                GradientStop { position: 1.0; color: "transparent" }
            }
        }
    }

    TextEdit {
        id: clipboard
        visible: false
        width: 0
        height: 0
    }

    Component {
        id: playerComponent
        MpvObject {}
    }

    property bool fullscreen: false
    // Persisted mirror of the user's "Show timecode in fullscreen" choice.
    property bool fullscreenTimecode: false
    // Which pair the top-left HUD pill shows: "elapsed" (position / total),
    // "remaining" (remaining / total) or "elapsed_remaining"
    // (position / remaining). Persisted as `timecodeFormat` in the settings.
    property string timecodeFormat: "elapsed"
    // Wall clock for the top-right pill. Ticked while the HUD is visible.
    property date clockNow: new Date()
    property bool chromeVisible: true
    property bool infoOpen: false
    property int infoTick: 0
    signal requestFullscreen(bool on)
    // Emitted when the reader follows the "see Downloads" toast link; main
    // wires it to the page stack so the modal cannot reach the stack itself.
    signal openDownloadsPage()

    ListModel {
        id: infoModel
    }

    Timer {
        interval: 1000
        repeat: true
        running: modal.infoOpen && modal.stage === "play"
        onTriggered: {
            modal.infoTick++
            modal.refreshInfoDetails()
        }
    }

    // After a wheel overscroll ends, spring the view back into bounds using
    // Flickable's built-in rebound animation.
    Timer {
        id: overscrollSettle
        interval: 120
        repeat: false
        property var view: null
        onTriggered: if (view && view.returnToBounds) view.returnToBounds()
    }

    function rawProp(name) {
        const p = playerLoader.item
        if (!p || !p.getProperty) return undefined
        try {
            return p.getProperty(name)
        } catch (e) {
            return undefined
        }
    }

    function validValue(v) {
        if (v === undefined || v === null) return false
        const s = String(v).trim()
        if (s.length === 0 || s === "\u2014") return false
        const low = s.toLowerCase()
        return low !== "unknown" && low !== "unavailable" && low !== "none"
    }

    function prop(name) {
        const p = playerLoader.item
        if (!p || !p.getProperty) return "\u2014"
        try {
            const v = p.getProperty(name)
            if (v === undefined || v === null || v === "") return "\u2014"
            if (typeof v === "number") return (Math.round(v * 100) / 100).toString()
            return String(v)
        } catch (e) { return "\u2014" }
    }

    function videoSize() {
        const w = prop("width")
        const h = prop("height")
        if (w === "\u2014" || h === "\u2014") return "\u2014"
        return w + " \u00d7 " + h
    }

    // --- Consistent windowed sizing --------------------------------------
    //
    // The windowed popup always takes 70% of the window's width, whatever
    // the video's own resolution: a 480p file and a 1080p file open at the
    // same size, on every window size. The old absolute pixel caps and the
    // "never upscale past the video's pixels" clamp are gone -- they were
    // what made the player tiny on big monitors and inconsistent between
    // opens. Height follows the video's aspect ratio so mpv never
    // letterboxes; only an unusually tall picture hits the height cap,
    // and the width shrinks with it to keep the aspect.
    //
    // Before a video is loaded the aspect is 16:9, so the release and file
    // stages share the same footprint and nothing resizes when playback
    // starts. Chrome is an overlay, so it needs no extra room reserved.
    //
    // `episodeLoadReady` is used as the tick that re-evaluates these bindings
    // when a new file's dimensions become known. mpv's properties are read on
    // demand (no change signal), so without a tick the binding would only run
    // once at start-up.
    readonly property real videoWidth: {
        const _tick = modal.episodeLoadReady
        const item = playerLoader.item
        if (!item || !item.getProperty) return 0
        const dw = Number(item.getProperty("dwidth"))
        if (isFinite(dw) && dw > 0) return dw
        const w = Number(item.getProperty("width"))
        return isFinite(w) && w > 0 ? w : 0
    }
    readonly property real videoHeight: {
        const _tick = modal.episodeLoadReady
        const item = playerLoader.item
        if (!item || !item.getProperty) return 0
        const dh = Number(item.getProperty("dheight"))
        if (isFinite(dh) && dh > 0) return dh
        const h = Number(item.getProperty("height"))
        return isFinite(h) && h > 0 ? h : 0
    }
    readonly property real videoAspect: {
        if (videoWidth > 0 && videoHeight > 0) return videoWidth / videoHeight
        return 16 / 9
    }
    // 70% of the window, always -- no absolute cap, no clamp to the
    // video's native pixel size.
    readonly property real fitMaxWidth:
        parent ? Math.round(parent.width * 0.70) : 860
    // Safety valve for unusually tall pictures only. A 16:9 video in a
    // 16:9 window lands at 70% of the height too, so this never bites
    // in the common case.
    readonly property real fitMaxHeight:
        parent ? Math.round(parent.height * 0.86) : 620
    readonly property real fittedWidth: {
        const aspect = videoAspect
        let w = fitMaxWidth
        if (w / aspect > fitMaxHeight) w = fitMaxHeight * aspect
        return Math.round(w)
    }
    readonly property real fittedHeight: {
        if (videoAspect <= 0) return 0
        return Math.round(fittedWidth / videoAspect)
    }

    parent: Overlay.overlay
    x: modal.fullscreen ? 0 : Math.round((parent.width - width) / 2)
    y: modal.fullscreen ? 0 : Math.round((parent.height - height) / 2)

    width: modal.fullscreen ? parent.width : modal.fittedWidth
    height: modal.fullscreen ? parent.height : modal.fittedHeight
    modal: true
    Overlay.modal: Rectangle {
        color: "#cc050508"
    }
    focus: true
    padding: 0
    // Clicking the dimmed background must not dismiss the player/watch popup;
    // close it explicitly with the header close button (or Escape windowed).
    closePolicy: (modal.fullscreen || modal.filesDrawerOpen
                  || quickPanel.kind !== "")
        ? Popup.NoAutoClose
        : Popup.CloseOnEscape

    function toggleFullscreen() {
        modal.fullscreen = !modal.fullscreen
        wakeChrome()
        modal.requestFullscreen(modal.fullscreen)
    }

    // Full UI (header + bottom bar). ONLY real pointer movement, fullscreen
    // toggles and skip actions call this.
    function wakeChrome() {
        modal.chromeVisible = true
        modal.seekOnlyVisible = false
        hideChrome.restart()
    }

    // A seek while the full UI is hidden peeks ONLY the timeline for 1.5 s.
    // If the full UI is already showing there is nothing to do.
    property bool seekOnlyVisible: false
    // Stays true through the fade-out after a peek, so the bar does not snap
    // back to its full layout while it is still visibly disappearing. Cleared
    // once the bar is fully hidden (see bottomControls.onVisibleChanged).
    property bool peekLatched: false
    function seekPeek() {
        if (modal.chromeVisible) return
        modal.peekLatched = true
        modal.seekOnlyVisible = true
        seekOnlyTimer.restart()
    }
    Timer {
        id: seekOnlyTimer
        interval: 1500
        onTriggered: modal.seekOnlyVisible = false
    }

    // --- Subtitles ride above the control bar -------------------------------
    //
    // mpv's `sub-margin-y` is measured as if the window were 720 px tall
    // (sub-scale-by-window), so the bar's height in Qt pixels is rescaled by
    // 720 / viewportHeight. Screen density cancels out because both numbers
    // are in the same logical units, and fullscreen vs windowed is handled by
    // reading the viewport's real height.
    readonly property real subBarGap: 10          // breathing room above the bar
    readonly property bool subBarShown:
        modal.stage === "play" && (modal.chromeVisible || modal.seekOnlyVisible)
    // How far to lift, as a PERCENT of the viewport height (what `sub-pos`
    // takes). Reading the viewport's real height makes this correct in both
    // windowed and fullscreen.
    readonly property real subLiftTarget: {
        const h = playerViewport.height
        if (!modal.subBarShown || h <= 0) return 0
        // 14 = the bar's bottom anchor margin.
        const reserved = bottomControls.height + 14 + modal.subBarGap
        return reserved / h * 100
    }
    property real subLift: subLiftTarget
    Behavior on subLift { NumberAnimation { duration: 200; easing.type: Easing.OutQuad } }
    onSubLiftChanged: modal.applySubMargin()

    function applySubMargin() {
        const p = playerLoader.item
        if (!p) return
        modal.applySubtitlePosition(p)
    }

    function applySubtitlePosition(p) {
        if (!p) return
        // `sub-pos` 100 = default bottom; lower values move subtitles up.
        // The style supplies the chosen vertical anchor/offset, and the
        // existing control-bar lift still applies while the bar is visible.
        p.setProperty("sub-pos",
            String(SubtitleStyle.subPos(modal.subtitleStyle, modal.subLift)))
    }

    function applySubtitleStyle() {
        const p = playerLoader.item
        if (!p) return
        const s = SubtitleStyle.normalize(modal.subtitleStyle)
        p.setProperty("sub-font", s.fontFamily)
        p.setProperty("sub-scale", String(s.scale))
        p.setProperty("sub-bold", s.bold)
        p.setProperty("sub-italic", s.italic)
        p.setProperty("sub-spacing", String(s.spacing))
        p.setProperty("sub-color", SubtitleStyle.mpvColor(s.color, s.opacity))
        p.setProperty("sub-outline-color", s.outlineColor)
        p.setProperty("sub-outline-size", String(s.outlineSize))
        p.setProperty("sub-border-style",
            s.boxEnabled ? "background-box" : "outline-and-shadow")
        // mpv uses sub-back-color for the shadow in outline-and-shadow mode and
        // for the background box in background-box mode. In box mode
        // sub-shadow-offset becomes the box padding, so keep a small minimum.
        p.setProperty("sub-back-color", s.boxEnabled
            ? SubtitleStyle.mpvColor(s.shadowColor, s.boxOpacity)
            : s.shadowColor)
        p.setProperty("sub-shadow-offset",
            String(s.boxEnabled ? Math.max(3, s.shadowSize) : s.shadowSize))
        p.setProperty("sub-align-x", s.alignX)
        p.setProperty("sub-margin-x", String(s.marginX))
        // "scale" is mpv's default: it applies sub-scale while preserving ASS
        // styling. "force" overrides fonts/colours on styled ASS subtitles too.
        // libass's selective override does not cover weight/slant, so feed
        // those through the style-override list as well; changing that list
        // makes mpv rebuild the ASS track immediately with the new style.
        //
        // Keep the override neutral until the new file has loaded. mpv only
        // rebuilds an existing ASS track when these options actually change,
        // so writing the same final values before and after loading used to
        // be a no-op and left the reopened episode looking unstyled. Applying
        // the final values at file-loaded is a real transition from the
        // neutral state above, just like toggling Force theme off and on.
        if (modal.subtitleTrackReady) {
            p.setProperty("sub-ass-style-overrides", s.forceAss
                ? "Bold=" + (s.bold ? "1" : "0")
                    + ",Italic=" + (s.italic ? "1" : "0")
                : "")
            p.setProperty("sub-ass-override", s.forceAss ? "force" : "scale")
        } else {
            p.setProperty("sub-ass-style-overrides", "")
            p.setProperty("sub-ass-override", "scale")
        }
        modal.applySubtitlePosition(p)
    }

    function doSkipIntro() {
        if (modal.episodeLoading) return
        if (bottomControls && bottomControls.castActive) return
        const p = playerLoader.item
        if (!p) return
        const chapters = p.chapterList
        if (chapters && chapters.length !== undefined) {
            for (var i = 0; i < chapters.length; i++) {
                const ch = chapters[i]
                if (ch && ch.title && modal.openingChapterPattern.test(ch.title)) {
                    if (i + 1 < chapters.length) {
                        p.setProperty("chapter", i + 1)
                        osdToast.trigger("forward", "Skipped " + ch.title)
                    } else {
                        p.command(["seek", String(p.duration), "absolute"])
                        osdToast.trigger("forward", "Skipped " + ch.title)
                    }
                    modal.wakeChrome()
                    return
                }
            }
        }
        modal.wakeChrome()
    }

    function doSkipEnding() {
        if (modal.episodeLoading) return
        if (bottomControls && bottomControls.castActive) return
        const p = playerLoader.item
        if (!p) return
        const chapters = p.chapterList
        if (chapters && chapters.length !== undefined) {
            for (var i = 0; i < chapters.length; i++) {
                const ch = chapters[i]
                if (ch && ch.title && modal.endingChapterPattern.test(ch.title)) {
                    if (i + 1 < chapters.length) {
                        p.setProperty("chapter", i + 1)
                        osdToast.trigger("forward", "Skipped " + ch.title)
                    } else {
                        p.command(["seek", String(p.duration), "absolute"])
                        osdToast.trigger("forward", "Skipped " + ch.title)
                    }
                    modal.wakeChrome()
                    return
                }
            }
        }
        modal.wakeChrome()
    }

    function currentChapterTitle() {
        if (modal.episodeLoading) return ""
        const p = playerLoader.item
        if (!p) return ""
        const chapters = p.chapterList
        if (!chapters || chapters.length === undefined || chapters.length === 0) return ""
        const pos = p.position || 0
        var title = ""
        for (var i = 0; i < chapters.length; i++) {
            const ch = chapters[i]
            if (ch && ch.time !== undefined && ch.time <= pos) title = ch.title || ""
            else break
        }
        return title
    }

    function doSkipSection() {
        if (modal.endingChapterPattern.test(modal.currentChapterTitle())) modal.doSkipEnding()
        else modal.doSkipIntro()
    }

    Shortcut {
        enabled: !modal.settingsOpen && modal.stage === "play" && modal.opened
        sequence: modal.sc("playPause", "Space")
        onActivated: {
            // Pause: OSD only (via onPausedChanged). Never wakes the chrome.
            if (bottomControls && bottomControls.castActive) {
                bottomControls.toggleCastPlayback()
            } else if (playerLoader.item) {
                playerLoader.item.command(["cycle", "pause"])
            }
        }
    }

    Shortcut {
        enabled: !modal.settingsOpen && modal.stage === "play" && modal.opened
        sequence: modal.sc("fullscreen", "F")
        onActivated: modal.toggleFullscreen()
    }

    Shortcut {
        enabled: modal.fullscreen && modal.opened
            && !modal.filesDrawerOpen
            && quickPanel.kind === ""
        sequence: "Escape"
        onActivated: modal.toggleFullscreen()
    }

    Shortcut {
        enabled: quickPanel.kind !== "" && modal.opened
        sequence: "Escape"
        onActivated: quickPanel.kind = ""
    }

    Shortcut {
        enabled: !modal.settingsOpen && modal.stage === "play" && modal.opened
        sequence: modal.sc("episodes", "E")
        onActivated: modal.toggleDrawer()
    }

    Shortcut {
        enabled: !modal.settingsOpen && modal.stage === "play" && modal.opened
        sequence: ","
        onActivated: modal.frameStep("frame-back-step")
    }

    Shortcut {
        enabled: !modal.settingsOpen && modal.stage === "play" && modal.opened
        sequence: "."
        onActivated: modal.frameStep("frame-step")
    }

    Shortcut {
        enabled: !modal.settingsOpen && modal.stage === "play" && modal.opened
        sequence: "PgUp"
        onActivated: modal.chapterStep(-1)
    }

    Shortcut {
        enabled: !modal.settingsOpen && modal.stage === "play" && modal.opened
        sequence: "PgDown"
        onActivated: modal.chapterStep(1)
    }

    Shortcut {
        enabled: modal.filesDrawerOpen && modal.opened
        sequence: "Escape"
        onActivated: modal.filesDrawerOpen = false
    }

    Shortcut {
        enabled: !modal.settingsOpen && modal.stage === "play" && modal.opened
        sequence: modal.sc("skip", "S")
        onActivated: modal.doSkipSection()
    }

    Shortcut {
        enabled: !modal.settingsOpen && modal.stage === "play" && modal.opened
        sequence: modal.sc("seekBack", "Left")
        onActivated: {
            if (bottomControls && (bottomControls.castActive || playerLoader.item)) {
                bottomControls.seekBy(-5)
                osdToast.trigger("rewind", "-5s")
            }
            modal.seekPeek()
        }
    }

    Shortcut {
        enabled: !modal.settingsOpen && modal.stage === "play" && modal.opened
        sequence: modal.sc("seekForward", "Right")
        onActivated: {
            if (bottomControls && (bottomControls.castActive || playerLoader.item)) {
                bottomControls.seekBy(5)
                osdToast.trigger("forward", "+5s")
            }
            modal.seekPeek()
        }
    }

    Shortcut {
        enabled: !modal.settingsOpen && modal.stage === "play" && modal.opened
        sequence: modal.sc("mute", "M")
        onActivated: {
            if (bottomControls && bottomControls.castViewActive) return
            if (playerLoader.item) {
                const nextMute = !playerLoader.item.muted
                playerLoader.item.setProperty("mute", nextMute)
                const currentVol = Math.round(playerLoader.item.volume || 100)
                osdToast.trigger(nextMute ? "mute" : "volume", nextMute ? "Muted" : currentVol + "%")
            }
        }
    }

    Shortcut {
        enabled: !modal.settingsOpen && modal.stage === "play" && modal.opened
        sequence: modal.sc("volumeUp", "Up")
        onActivated: {
            if (bottomControls && bottomControls.castViewActive) return
            if (playerLoader.item) {
                const vol = Math.min(200, Math.round((playerLoader.item.volume || 100) + 5))
                playerLoader.item.setProperty("volume", vol)
                osdToast.trigger("volume", vol + "%")
            }
        }
    }

    Shortcut {
        enabled: !modal.settingsOpen && modal.stage === "play" && modal.opened
        sequence: modal.sc("volumeDown", "Down")
        onActivated: {
            if (bottomControls && bottomControls.castViewActive) return
            if (playerLoader.item) {
                const vol = Math.max(0, Math.round((playerLoader.item.volume || 0) - 5))
                playerLoader.item.setProperty("volume", vol)
                osdToast.trigger(vol === 0 ? "mute" : "volume", vol + "%")
            }
        }
    }

    Timer {
        id: hideChrome
        interval: 2500
        onTriggered: {
            if ((modal.fullscreen && topBarHover.hovered)
                    || bottomControlsHover.hovered
                    || modal.settingsOpen
                    || modal.filesDrawerOpen
                    || quickPanel.kind !== ""
                    || modal.infoOpen
                    || topBarHover.hovered
                    || bottomControls.chapterMenuOpen
                    || bottomControls.castMenuOpen) {
                hideChrome.restart()
            } else {
                modal.chromeVisible = false
            }
        }
    }

    onStageChanged: {
        if (modal.stage === "play") modal.wakeChrome()
        else {
            modal.filesDrawerOpen = false
            quickPanel.kind = ""
            modal.infoOpen = false
        }
    }

    // Whether the Continue record has been written for this playback.
    //
    // Deliberately separate from `recordWatchPosition`, which fires every five
    // seconds: this must happen ONCE, and only after the player has reported a
    // real duration.
    property bool lastPlayedRecorded: false

    Timer {
        interval: 5000
        repeat: true
        running: modal.stage === "play" && modal.opened && !modal.episodeLoading
        onTriggered: {
            const p = playerLoader.item
            if (!p || modal.episodeLoading || !modal.backend || modal.animeId <= 0) return
            const pos = p.position || 0
            const dur = p.duration || 0
            if (pos > 0) {
                modal.backend.recordWatchPosition(modal.animeId, modal.episodeNumber, pos, dur)
            }

            // The Continue record waits for a REAL duration.
            //
            // It used to be written when the stream URL resolved, which is
            // before playback starts -- so the disc moved to the top with no
            // duration to show, and a playback that never actually began still
            // claimed to have been watched. `duration` is only known once the
            // container is open, so this is the first honest moment.
            if (!modal.lastPlayedRecorded && dur > 0) {
                modal.lastPlayedRecorded = true
                modal.backend.recordLastPlayed(
                    modal.animeId, modal.episodeNumber, modal.animeProvider)
            }
            modal.maybePrefetchNextEpisode()
        }
    }

    property int loadedAnimeId: 0
    // The episode the release list currently belongs to. Tracked beside the
    // anime id because a different episode of the SAME work is a different
    // search: without it, Ep1 -> Ep2 skipped the fetch entirely and the old
    // list stayed on screen.
    property int loadedEpisode: 0
    property var shortcutMap: ({})
    property var appSettings: ({})
    // False until the first `settings_ready` gives us the full object. Writing
    // a partial `{}` back would reset every other preference to its default.
    property bool appSettingsLoaded: false
    property var subtitleStyle: SubtitleStyle.normalize(null)
    property bool subtitleSavePending: false
    // False until the current file has finished loading. ASS overrides are
    // applied only after this flips true so mpv actually rebuilds the track
    // with the saved theme (see applySubtitleStyle).
    property bool subtitleTrackReady: false

    Timer {
        id: subtitleSaveTimer
        interval: 140
        repeat: false
        onTriggered: modal.flushSubtitleSave()
    }

    function setSubtitleStyle(style, immediate) {
        const next = SubtitleStyle.normalize(style)
        const s = Object.assign({}, modal.appSettings)
        s.subtitleStyle = next
        modal.appSettings = s
        modal.subtitleStyle = next
        modal.applySubtitleStyle()
        modal.subtitleSavePending = true
        if (!modal.appSettingsLoaded) {
            // The pending style will be merged into the full settings object
            // and written as soon as `onSettingsReady` arrives.
            subtitleSaveTimer.stop()
            return
        }
        if (immediate === true) modal.flushSubtitleSave()
        else subtitleSaveTimer.restart()
    }

    function flushSubtitleSave() {
        subtitleSaveTimer.stop()
        if (!modal.subtitleSavePending || !modal.appSettingsLoaded) return
        modal.subtitleSavePending = false
        if (modal.backend) modal.backend.setSettings(JSON.stringify(modal.appSettings))
    }

    function sc(action, fallback) {
        const v = shortcutMap[action]
        return (v && v.length > 0) ? v : fallback
    }

    function setShortcut(action, sequence) {
        const next = Object.assign({}, shortcutMap)
        if (sequence && sequence.length > 0) next[action] = sequence
        else delete next[action]
        modal.shortcutMap = next

        const s = Object.assign({}, modal.appSettings)
        s.shortcuts = next
        modal.appSettings = s
        if (modal.backend) modal.backend.setSettings(JSON.stringify(s))
    }

    function setResume(behavior, rewind) {
        const s = Object.assign({}, modal.appSettings)
        s.resumeBehavior = behavior
        s.resumeRewindSeconds = Math.max(0, Math.round(rewind))
        modal.appSettings = s
        if (modal.backend) modal.backend.setSettings(JSON.stringify(s))
    }

    function setAutoPlayNext(enabled) {
        const s = Object.assign({}, modal.appSettings)
        s.autoPlayNext = enabled === true
        modal.appSettings = s
        if (modal.backend) modal.backend.setSettings(JSON.stringify(s))
    }

    function setAutoPickSimilarNextRelease(enabled) {
        const s = Object.assign({}, modal.appSettings)
        s.autoPickSimilarNextRelease = enabled === true
        modal.appSettings = s
        if (modal.backend) modal.backend.setSettings(JSON.stringify(s))
        if (enabled !== true) {
            const awaitingNext = modal.nextAdvancePending
            modal.clearNextReleasePlan()
            if (awaitingNext) {
                modal.openNextEpisodeReleases()
            }
        } else {
            modal.maybePrefetchNextEpisode()
        }
    }

    function setFullscreenTimecode(enabled) {
        const s = Object.assign({}, modal.appSettings)
        s.fullscreenTimecode = enabled === true
        modal.appSettings = s
        modal.fullscreenTimecode = enabled === true
        if (modal.backend) modal.backend.setSettings(JSON.stringify(s))
    }

    function setTimecodeFormat(format) {
        const value = modal.validTimecodeFormat(format)
        const s = Object.assign({}, modal.appSettings)
        s.timecodeFormat = value
        modal.appSettings = s
        modal.timecodeFormat = value
        if (modal.backend) modal.backend.setSettings(JSON.stringify(s))
    }

    Connections {
        target: modal.backend
        function onSettingsReady(json) {
            const s = JSON.parse(json)
            if (!s) return
            const hadAutoPick = modal.autoPickSimilarNextRelease
            const hadPendingStyle = modal.subtitleSavePending
            if (hadPendingStyle) {
                // A subtitle edit is waiting for its save (or the initial
                // settings read that it had to wait for). Keep the newer local
                // style instead of letting an older broadcast win.
                const keepStyle = modal.subtitleStyle
                s.subtitleStyle = keepStyle
                modal.appSettings = s
                modal.subtitleStyle = SubtitleStyle.normalize(keepStyle)
            } else {
                modal.appSettings = s
                modal.subtitleStyle = SubtitleStyle.normalize(s.subtitleStyle)
            }
            modal.appSettingsLoaded = true
            if (modal.stage === "play") modal.applySubtitleStyle()
            if (hadPendingStyle && !subtitleSaveTimer.running) {
                // A pre-load edit stopped the debounce timer; persist it now
                // that the rest of the settings are known. Deferred so the
                // synchronous `settings_ready` reply does not re-enter here.
                Qt.callLater(function() {
                    if (modal.subtitleSavePending) modal.flushSubtitleSave()
                })
            }
            modal.shortcutMap = s.shortcuts || ({})
            modal.fullscreenTimecode = s.fullscreenTimecode === true
            modal.timecodeFormat = modal.validTimecodeFormat(s.timecodeFormat)
            // A settings save from elsewhere (the global Settings popup) must
            // have the same effect as the in-player switch.
            if (hadAutoPick && !modal.autoPickSimilarNextRelease) {
                if (modal.nextAdvancePending) {
                    modal.clearNextReleasePlan()
                    modal.openNextEpisodeReleases()
                } else if (modal.nextReleaseState !== "idle") {
                    modal.clearNextReleasePlan()
                }
            } else if (!hadAutoPick && modal.autoPickSimilarNextRelease) {
                modal.maybePrefetchNextEpisode()
            }
        }
    }

    // Open the modal for a specific search, clearing everything the PREVIOUS
    // open left behind.
    //
    // Every caller goes through here rather than setting the fields by hand.
    // The hand-rolled version left `resumeLast` sticky (so a detail-page open
    // could replay the last release from a different work) and kept the old
    // release list when only the episode changed.
    //
    // `mode` is "episodes" or "packs"; `resumeLast` asks the backend for the
    // remembered release of this work instead of searching.
    // `provider` is the id's namespace, defaulting to AniList for callers that
    // predate the parameter. Without it the modal's own `getAnime` would ask
    // AniList for a Kitsu id and fetch a different work.
    function openFor(anime, mal, episode, absolute, mode, resumeLast, provider, cachedSource) {
        // Per-open search state. The generation bump orphans any reply still
        // in flight from the previous open.
        modal.searchGeneration += 1
        modal.abandonAdd()
        modal.streamResolved = false
        modal.localPlayback = false
        modal.ramFallback = false
        modal.animeProvider = provider || "anilist"
        modal.loadedAnimeId = 0
        modal.loadedEpisode = 0
        modal.titles = []
        modal.releases = []
        modal.badges = ({})
        modal.error = ""
        modal.episodeThumbnail = ""
        modal.animeBanner = ""
        modal.animeTitle = ""
        modal.resetClearLogo()
        modal.searching = true
        modal.searched = true
        modal.probing = false
        modal.releaseTitle = ""
        modal.releaseMagnet = ""
        modal.releaseQuery = ""
        modal.resolutionFilter = []
        modal.sourceFilter = ""
        modal.failedSources = []
        modal.releaseSortKey = "match"
        modal.releaseSortDesc = true
        modal.stage = "releases"

        // Resume state, so a previous "continue" cannot leak into this open.
        modal.resumeLast = resumeLast === true
        modal.resumeFileIdx = -1
        modal.directResume = false
        modal.cachedEpisodeOpen = false
        const hasCachedSource = !modal.resumeLast
            && cachedSource && cachedSource.kind === "torrent"
            && cachedSource.path
            && cachedSource.fileIdx !== undefined && cachedSource.fileIdx !== null
            && cachedSource.fileIdx >= 0
        modal.pendingCachedSource = hasCachedSource ? cachedSource : null
        modal.resumeHandled = false
        modal.resumeEligible = true
        modal.resumePromptOpen = false
        modal.resumeSeekTarget = -1
        modal.pendingResume = null
        modal.episodeLoading = false
        if (modal.resumeLast) {
            // Open directly into the player loading view. A resume must never
            // paint the release stage's "Searching indexers…" spinner while
            // the backend resolves the remembered source.
            modal.searching = false
            modal.stage = "play"
            modal.episodeLoading = true
        } else if (modal.pendingCachedSource !== null) {
            // Same idea for an episode found inside a cached pack: go straight
            // to the player loading view and never flash an indexer search.
            modal.searching = false
            modal.stage = "play"
            modal.episodeLoading = true
        }
        modal.lastPlayedRecorded = false
        modal.nextEpisodeDismissed = false
        modal.episodeEnded = false
        modal.nextReleaseOpening = false
        modal.clearNextReleasePlan()
        modal.episodeCatalogue = ({})
        modal.episodeCatalogueKey = ""
        modal.episodeCatalogueRequested = false
        modal.clearAnimeAvailability()

        // Identity.
        modal.animeId = anime
        modal.malId = mal
        modal.episodeNumber = episode
        modal.absoluteEpisode = absolute
        modal.releaseMode = mode
        // An AniList page's id already IS the AniList id, so the loading splash
        // can request the logo immediately instead of waiting for metadata.
        // Kitsu waits for `animeReady` to carry the mapped id.
        if (modal.animeProvider === "anilist") modal.setAnimeAnilistId(anime)

        modal.seedAnimeFacts()
        modal.ensureEpisodeCatalogue()
        modal.open()
    }

    // Open a clicked episode from the detail-page grid. When a previously
    // played release for this work has cached `.torrent` metadata, match the
    // episode to its file and play that file directly. Any miss or error falls
    // through to `openFor(..., resumeLast=false)`, which searches normally.
    function openEpisode(anime, mal, episode, absolute, mode, provider) {
        let source = null
        if (modal.backend && anime > 0 && episode > 0) {
            try {
                source = JSON.parse(modal.backend.resolveCachedEpisode(
                    anime, provider || "anilist", episode,
                    Math.max(0, absolute - episode)))
            } catch (e) {
                source = null
            }
        }
        modal.openFor(anime, mal, episode, absolute, mode, false, provider, source)
    }

    // Begin a direct cached-pack open: already have the target file index, so
    // keep the player loading stage until `onTorrentAdded` confirms the file.
    function beginCachedEpisode(source) {
        if (!source || source.kind !== "torrent" || !source.path
                || source.fileIdx === undefined || source.fileIdx === null
                || source.fileIdx < 0) return false
        modal.resumeLast = false
        modal.pendingCachedSource = null
        modal.cachedEpisodeOpen = true
        modal.directResume = true
        modal.resumeFileIdx = source.fileIdx
        modal.releaseTitle = source.name || ""
        modal.releaseMagnet = source.magnet || ""
        modal.searching = false
        modal.episodeLoading = true
        modal.stage = "play"
        modal.loadedAnimeId = modal.animeId
        modal.loadedEpisode = modal.episodeNumber
        modal.advanceEpisodeLoadFill(0.08, 180)
        modal.requestAdd(source.path, true)
        return true
    }

    // A cached pack that cannot be opened must not replace the release list
    // with an error: drop it and run the normal search for the clicked episode.
    function fallbackCachedEpisodeToSearch() {
        if (!modal.cachedEpisodeOpen) return
        modal.cachedEpisodeOpen = false
        modal.directResume = false
        modal.resumeLast = false
        modal.resumeFileIdx = -1
        modal.episodeLoading = false
        modal.nextReleaseOpening = false
        modal.clearNextReleasePlan()
        modal.error = ""
        modal.searched = false
        modal.searching = true
        modal.releaseTitle = ""
        modal.releaseMagnet = ""
        modal.chosenIdx = -1
        modal.playingUrl = ""
        modal.files = []
        modal.progress = null
        if (modal.torrentId >= 0) {
            modal.backend.releaseTorrent(modal.torrentId)
            modal.backend.removeTorrent(modal.torrentId)
            modal.torrentId = -1
        }
        modal.stage = "releases"
        // Metadata may already be here (then search now) or still in flight
        // (`onAnimeReady` fires the search once the stage is no longer play).
        if (modal.titles.length > 0) modal.search()
    }

    // Opened from the Downloads page. The payload is a JSON object containing
    // the anime identity plus every completed file for that anime. Rows use the
    // same shape as torrent files (idx/name/lengthBytes) so the existing player
    // stage and list can be reused unchanged.
    function openDownloads(payload) {
        let data = null
        try { data = JSON.parse(payload) } catch (e) { data = null }
        if (!data || !data.files || data.files.length === 0) return

        modal.teardown()
        modal.searchGeneration += 1
        modal.localPlayback = true
        modal.animeProvider = data.provider || "anilist"
        modal.animeId = data.animeId || 0
        modal.malId = 0
        modal.titles = []
        modal.releases = []
        modal.badges = ({})
        modal.error = ""
        modal.searching = false
        modal.searched = false
        modal.probing = false
        modal.releaseTitle = data.title || "Downloads"
        modal.releaseMagnet = ""
        modal.releaseQuery = ""
        modal.resolutionFilter = []
        modal.sourceFilter = ""
        modal.failedSources = []
        modal.releaseMode = "episodes"
        modal.episodeThumbnail = data.coverImage || ""
        modal.animeBanner = data.bannerImage || data.coverImage || ""
        modal.animeTitle = data.title || "Downloads"
        modal.resetClearLogo()
        if (modal.animeProvider === "anilist") modal.setAnimeAnilistId(modal.animeId)
        modal.seedAnimeFacts()
        modal.files = data.files
        modal.loadedAnimeId = 0
        modal.loadedEpisode = 0
        modal.lastPlayedRecorded = false
        modal.resumeEligible = true
        modal.nextEpisodeDismissed = false
        modal.episodeEnded = false
        modal.nextReleaseOpening = false
        modal.clearNextReleasePlan()
        modal.episodeCatalogue = ({})
        modal.episodeCatalogueKey = ""
        modal.episodeCatalogueRequested = false
        modal.clearAnimeAvailability()
        modal.downloadStatus = ""
        if (modal.animeId > 0) modal.ensureEpisodeCatalogue()

        let selected = -1
        for (let i = 0; i < modal.files.length; i++) {
            if (String(modal.files[i].recordId) === String(data.selectedId)) {
                selected = i
                break
            }
        }
        if (selected < 0) selected = 0
        modal.playLocal(selected)
        if (!modal.opened) modal.open()
    }

    onOpened: {
        if (!backend || animeId <= 0) return
        backend.getSettings()
        // The downloaded list is already complete; there is nothing to search.
        if (modal.localPlayback) return
        if (modal.resumeLast) {
            // Already on the player stage with its loading overlay; `openFor`
            // set that before the popup became visible.
            modal.backend.getAnime(animeId, modal.animeProvider)
            // Not `getLastRelease`: the answer depends on what is still on
            // disk, so the backend picks between a finished file, cached
            // `.torrent` metadata and the remembered magnet.
            modal.backend.playResume(animeId, modal.animeProvider, modal.episodeNumber)
            return
        }
        if (modal.pendingCachedSource !== null) {
            // The episode grid already matched this episode inside a cached
            // pack. Fetch metadata for the header while the known file loads.
            modal.backend.getAnime(animeId, modal.animeProvider)
            modal.beginCachedEpisode(modal.pendingCachedSource)
            return
        }
        // Guard on BOTH ids: a different episode of the same work needs its own
        // search. `openFor` clears these, so this is a safety net for any
        // future path that forgets to.
        if (loadedAnimeId !== animeId || loadedEpisode !== episodeNumber) {
            loadedAnimeId = animeId
            loadedEpisode = episodeNumber
            titles = []
            releases = []
            badges = ({})
            error = ""
            searching = true
            backend.getAnime(animeId, modal.animeProvider)
        }
    }

    onClosed: {
        modal.flushSubtitleSave()
        // Safety net for a short watch: the five-second timer is what normally
        // records the Continue entry, so closing before the first tick would
        // otherwise leave nothing behind even though playback did start.
        //
        // Guarded on a REAL duration, exactly like the timer. That is what
        // separates "watched for a moment" from "opened the modal and backed
        // out": the former has an open container and reports one, the latter
        // never started a player at all.
        //
        // This used to fire unconditionally, which is why clicking an episode
        // and closing the popup moved the disc without anything having played.
        modal.savePositionNow()
        const p = playerLoader.item
        if (!modal.episodeLoading && !modal.lastPlayedRecorded
                && p && (p.duration || 0) > 0
                && modal.backend && modal.animeId > 0) {
            modal.lastPlayedRecorded = true
            modal.backend.recordLastPlayed(
                modal.animeId, modal.episodeNumber, modal.animeProvider)
        }
        modal.teardown()
    }

    function savePositionNow() {
        if (modal.episodeLoading) return
        const p = playerLoader.item
        if (!p || !modal.backend || modal.animeId <= 0) return
        const pos = (p.position || 0) > 0 ? p.position : (modal.lastPlayhead || 0)
        const dur = p.duration || 0
        if (pos > 0) {
            modal.backend.recordWatchPosition(
                modal.animeId, modal.episodeNumber, pos, dur)
        }
    }

    // Persist where the episode being left actually stopped before its
    // episode number is overwritten by the next file. Also records the
    // Continue entry if the five-second timer had not fired yet.
    function finishCurrentEpisode() {
        if (modal.episodeLoading) return
        const p = playerLoader.item
        if (!p || !modal.backend || modal.animeId <= 0) return
        modal.savePositionNow()
        if (!modal.lastPlayedRecorded && (p.duration || 0) > 0) {
            modal.lastPlayedRecorded = true
            modal.backend.recordLastPlayed(
                modal.animeId, modal.episodeNumber, modal.animeProvider)
        }
    }

    // Per-episode state that must not carry from one file to the next.
    function resetEpisodeState() {
        modal.streamResolved = false
        modal.lastPlayedRecorded = false
        modal.resumeHandled = false
        modal.resumePromptOpen = false
        modal.resumeSeekTarget = -1
        modal.pendingResume = null
        modal.reloadAttempts = 0
        modal.reloadSeekTarget = -1
        modal.lastPlayhead = 0
        modal.nextEpisodeDismissed = false
        modal.episodeEnded = false
        modal.episodeLoading = true
        modal.clearNextReleasePlan()
    }

    // Adopt the selected file's episode number. An open that already knows
    // its episode (a single-episode search, or a resume) keeps it and shifts
    // by the file-number delta, preserving an absolute-numbering offset. A
    // season pack opens with episode 0 and takes the number from the file.
    function applySelectedEpisode(file, switching) {
        if (!file) return
        const parsed = modal.episodeOfFile(file)
        if (parsed <= 0) return
        if (modal.episodeNumber <= 0) {
            modal.episodeNumber = parsed
            modal.absoluteEpisode = parsed
            return
        }
        if (!switching) return
        const current = modal.fileByIdx(modal.chosenIdx)
        const currentParsed = modal.episodeOfFile(current)
        if (currentParsed > 0) {
            const delta = parsed - currentParsed
            if (delta !== 0) {
                modal.episodeNumber = Math.max(1, modal.episodeNumber + delta)
                modal.absoluteEpisode = Math.max(1, modal.absoluteEpisode + delta)
            }
        } else {
            modal.episodeNumber = parsed
            modal.absoluteEpisode = parsed
        }
    }

    // Step to the adjacent episode in the same pack (or downloaded list). If
    // the torrent has no next file, find the next episode across releases (or
    // fall back to the normal release list). Returns false when neither exists.
    function advanceEpisode(delta) {
        const file = modal.adjacentEpisodeFile(delta)
        if (file) {
            modal.resumeEligible = false
            if (modal.localPlayback) {
                for (let i = 0; i < modal.files.length; i++) {
                    if (modal.files[i].idx === file.idx)
                        return modal.playLocal(i)
                }
                return false
            }
            modal.play(file.idx)
            return true
        }
        if (delta > 0 && modal.requestNextEpisodeRelease()) return true
        return false
    }

    // --- Next episode across releases -------------------------------------

    // Invalidate any in-flight similar-release request and drop its result.
    function clearNextReleasePlan() {
        modal.nextReleaseGeneration += 1
        modal.nextReleaseTag = ""
        modal.nextReleaseState = "idle"
        modal.nextRelease = null
        modal.nextReleaseRequested = false
        modal.nextAdvancePending = false
    }

    // The current release title and chosen file name the similarity pass
    // matches against.
    function nextReleaseReference() {
        const raw = modal.chosenFileName() || ""
        const file = raw.length > 0
            ? String(raw).split("/").pop().split("\\").pop() : ""
        // The release title carries the group and release-level tags; the
        // chosen file name can carry more specific tags inside a pack. Merge
        // both when present so neither loses a trait the other names.
        if (modal.releaseTitle.length > 0 && file.length > 0)
            return modal.releaseTitle + " " + file
        if (modal.releaseTitle.length > 0) return modal.releaseTitle
        return file
    }

    // Whether the file picked inside the pre-selected next release really is
    // the requested episode. A single unnamed video can rely on the release
    // title; a multi-file torrent without a numbered match must not silently
    // play the wrong file.
    function nextReleaseFileAcceptable(file) {
        if (!file) return false
        const parsed = modal.episodeOfFile(file)
        if (parsed > 0) {
            const current = modal.episodeNumber
            const absolute = current + modal.offset()
            return parsed === current || parsed === absolute
        }
        let playable = 0
        for (let i = 0; i < modal.files.length; i++) {
            if (modal.isPlayableFile(modal.files[i])) playable++
        }
        return playable <= 1
    }

    // Start (or reuse) the backend search + similarity pick for the next
    // episode. No-op while one is already searching or a result is ready.
    function startNextReleaseSearch() {
        if (modal.nextReleaseState === "searching"
                || modal.nextReleaseState === "ready") return true
        if (!modal.backend || modal.titles.length === 0
                || modal.episodeNumber <= 0) {
            modal.nextReleaseState = "unavailable"
            modal.nextReleaseRequested = true
            if (modal.nextAdvancePending) {
                modal.nextAdvancePending = false
                modal.openNextEpisodeReleases()
            }
            return false
        }
        modal.nextReleaseRequested = true
        modal.nextReleaseState = "searching"
        modal.nextRelease = null
        modal.nextReleaseGeneration += 1
        modal.nextReleaseTag = "next-" + modal.nextReleaseGeneration
        modal.backend.findSimilarNextRelease(
            modal.nextReleaseTag,
            JSON.stringify(modal.titles),
            modal.nextReleaseReference(),
            modal.nextEpisodeNumber(),
            modal.nextAbsoluteEpisode())
        return true
    }

    // Fire the background prefetch once playback crosses ~80%. Runs from the
    // five-second watch-position tick, so it stays within a few seconds of
    // the threshold and never starts at episode start.
    function maybePrefetchNextEpisode() {
        if (!modal.autoPickSimilarNextRelease) return
        if (modal.stage !== "play" || modal.episodeLoading || modal.localPlayback) return
        if (!modal.hasNextEpisode) return
        if (modal.nextEpisodeFile !== null || modal.episodeNumber <= 0) return
        if (modal.nextEpisodeDismissed || modal.nextReleaseRequested) return
        if (modal.nextReleaseState !== "idle") return
        if (!modal.backend || modal.titles.length === 0) return
        const p = playerLoader.item
        if (!p) return
        const dur = p.duration || 0
        const pos = p.position || 0
        if (dur <= 0 || pos / dur < 0.8) return
        modal.startNextReleaseSearch()
    }

    // Advance to the next episode when there is no adjacent file in the
    // current torrent. Uses the ready prefetch, attaches to an in-flight
    // search, or runs the search live; any failure falls back to the normal
    // next-episode release list.
    function requestNextEpisodeRelease() {
        if (!modal.hasNextEpisode || modal.episodeLoading || modal.localPlayback
                || modal.episodeNumber <= 0)
            return false
        const nextEp = modal.nextEpisodeNumber()
        if (nextEp <= 0) return false

        // Persist the episode being left before the number changes or the
        // loading guard makes saving skip.
        modal.resumeEligible = false
        modal.finishCurrentEpisode()

        if (modal.nextReleaseState === "ready" && modal.nextRelease) {
            modal.openNextRelease(modal.nextRelease)
            return true
        }
        if (modal.nextReleaseState === "searching") {
            modal.nextAdvancePending = true
            modal.episodeLoading = true
            modal.advanceEpisodeLoadFill(0.05, 160)
            return true
        }
        if (!modal.autoPickSimilarNextRelease
                || modal.nextReleaseState === "unavailable"
                || modal.nextReleaseState === "ready") {
            modal.openNextEpisodeReleases()
            return true
        }

        // Clicked before the 80% prefetch threshold: run the same search live.
        modal.nextAdvancePending = true
        modal.episodeLoading = true
        modal.advanceEpisodeLoadFill(0.05, 160)
        modal.startNextReleaseSearch()
        return true
    }

    // The similar-release search found nothing reliable (or the feature is
    // off): update the episode number and show the normal release list.
    function openNextEpisodeReleases() {
        if (modal.localPlayback || modal.episodeNumber <= 0) return false
        const nextEp = modal.nextEpisodeNumber()
        const nextAbs = modal.nextAbsoluteEpisode()
        if (nextEp <= 0) return false
        modal.episodeNumber = nextEp
        modal.absoluteEpisode = nextAbs
        modal.showNextEpisodeSearch()
        return true
    }

    // Leave the player and run the normal episode search for the current
    // `episodeNumber` (already set to the next episode by the caller).
    function showNextEpisodeSearch() {
        modal.abandonAdd()
        modal.resumeEligible = false
        modal.resumeLast = false
        modal.directResume = false
        modal.cachedEpisodeOpen = false
        modal.pendingCachedSource = null
        modal.nextReleaseOpening = false
        modal.episodeLoading = false
        modal.episodeEnded = false
        modal.nextEpisodeDismissed = false
        modal.nextAdvancePending = false
        modal.localPlayback = false
        modal.clearNextReleasePlan()
        if (modal.backend) {
            if (bottomControls) bottomControls.stopCast(false)
            modal.stopPlayer()
            if (modal.torrentId >= 0) {
                modal.backend.releaseTorrent(modal.torrentId)
                modal.backend.removeTorrent(modal.torrentId)
                modal.torrentId = -1
            }
        }
        modal.playingUrl = ""
        modal.chosenIdx = -1
        modal.files = []
        modal.progress = null
        modal.releaseTitle = ""
        modal.releaseMagnet = ""
        modal.releaseQuery = ""
        modal.releaseSortKey = "match"
        modal.releaseSortDesc = true
        modal.releaseMode = "episodes"
        modal.releases = []
        modal.badges = ({})
        modal.error = ""
        modal.probing = false
        modal.stage = "releases"
        modal.loadedEpisode = modal.episodeNumber
        if (modal.titles.length > 0) {
            modal.search()
        } else {
            modal.searching = true
            modal.searched = false
            if (modal.backend && modal.animeId > 0) {
                modal.loadedAnimeId = modal.animeId
                modal.backend.getAnime(modal.animeId, modal.animeProvider)
            }
        }
    }

    // Open the pre-selected next release directly: tear down the old torrent,
    // move to the next episode number and keep the player loading stage until
    // the new torrent resolves its matching file.
    function openNextRelease(release) {
        if (!release || !release.magnetUri) {
            modal.openNextEpisodeReleases()
            return
        }
        const nextEp = modal.nextEpisodeNumber()
        const nextAbs = modal.nextAbsoluteEpisode()
        if (nextEp <= 0) return

        modal.resumeEligible = false
        modal.releaseTitle = release.title || ""
        modal.releaseMagnet = release.magnetUri || ""
        modal.releaseMode = "episodes"
        modal.error = ""
        modal.searching = false
        modal.searched = false
        modal.releases = []
        modal.badges = ({})
        modal.directResume = false
        modal.cachedEpisodeOpen = false
        modal.resumeLast = false
        modal.pendingCachedSource = null
        modal.stage = "play"
        if (bottomControls) bottomControls.stopCast(false)
        modal.stopCurrentFile()
        if (modal.torrentId >= 0) {
            modal.backend.releaseTorrent(modal.torrentId)
            modal.backend.removeTorrent(modal.torrentId)
            modal.torrentId = -1
        }
        modal.chosenIdx = -1
        modal.files = []
        modal.playingUrl = ""
        modal.progress = null
        modal.episodeNumber = nextEp
        modal.absoluteEpisode = nextAbs
        modal.resetEpisodeState()
        modal.advanceEpisodeLoadFill(0.08, 180)
        modal.nextReleaseOpening = true
        modal.requestAdd(modal.releaseMagnet, false)
    }

    // The chosen next release failed to add or had no file for the next
    // episode: show the normal release list for that episode instead of
    // failing silently. The episode number is already the next one.
    function fallbackNextReleaseToSearch() {
        if (!modal.nextReleaseOpening && !modal.nextAdvancePending) return
        modal.nextReleaseOpening = false
        modal.nextAdvancePending = false
        modal.episodeLoading = false
        modal.showNextEpisodeSearch()
    }

    function displayTitle(item) {
        return TitlePreference.title(item)
    }

    function offset() {
        return Math.max(0, modal.absoluteEpisode - modal.episodeNumber)
    }

    function fileNameFor(idx) {
        for (let i = 0; i < modal.files.length; i++) {
            if (modal.files[i].idx === idx) return modal.files[i].name || ""
        }
        return ""
    }

    // `bufferingDelayed`, not `buffering`: the raw flag flickers on
    // sub-second demuxer hiccups and made the panel flash over healthy
    // video. The delayed flag only reports a stall that persisted.
    function playerBuffering() {
        const p = playerLoader.item
        return p !== null && p.bufferingDelayed === true
    }

    function loadStream() {
        const p = playerLoader.item
        if (p === null || modal.playingUrl.length === 0) return
        modal.reloadAttempts = 0
        modal.subtitleTrackReady = false
        modal.applySubtitleStyle()
        if (modal.episodeLoading) modal.advanceEpisodeLoadFill(0.62, 320)
        p.command(["loadfile", modal.playingUrl, "replace"])
    }

    function formatSize(bytes) {
        if (!bytes || bytes <= 0) return ""
        const units = ["B", "KB", "MB", "GB", "TB"]
        let v = bytes, u = 0
        while (v >= 1024 && u < units.length - 1) { v /= 1024; u++ }
        return v.toFixed(v < 10 && u > 0 ? 1 : 0) + " " + units[u]
    }

    function percent(f) {
        return Math.round(Math.min(Math.max(f, 0), 1) * 100)
    }

    function fileFraction() {
        if (modal.progress === null || modal.chosenIdx < 0) return 0
        const per = modal.progress.fileProgress || []
        const done = per[modal.chosenIdx] || 0
        let total = 0
        for (const f of modal.files) {
            if (f.idx === modal.chosenIdx) total = f.lengthBytes
        }
        if (total <= 0) return 0
        return Math.min(done / total, 1)
    }

    function badgeColor(index) {
        const b = modal.badges[index]
        if (b === "green") return Theme.healthGreen
        if (b === "yellow") return Theme.healthYellow
        if (b === "red") return Theme.healthRed
        return Theme.inkFaint
    }

    // A broadcast/radar glyph: this control asks the trackers and swarm
    // whether the release is actually reachable, rather than just opening it.
    function availabilityIcon(fill) {
        const path = "M12 11c-1.1 0-2 .9-2 2s.9 2 2 2 2-.9 2-2-.9-2-2-2zm6 2c0-3.31-2.69-6-6-6s-6 2.69-6 6c0 2.22 1.21 4.15 3 5.19l1-1.74c-1.19-.7-2-1.97-2-3.45 0-2.21 1.79-4 4-4s4 1.79 4 4c0 1.48-.81 2.75-2 3.45l1 1.74c1.79-1.04 3-2.97 3-5.19zm-6-10C6.48 3 2 7.48 2 13c0 3.7 2.01 6.92 4.99 8.65l1-1.73C5.61 18.53 4 15.96 4 13c0-4.42 3.58-8 8-8s8 3.58 8 8c0 2.96-1.61 5.53-4 6.92l1 1.73C19.99 19.92 22 16.7 22 13c0-5.52-4.48-10-10-10z"
        const xml = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='" + fill + "'><path d='" + path + "'/></svg>"
        return "data:image/svg+xml," + encodeURIComponent(xml)
    }

    function copyIcon(fill) {
        const path = "M16 1H4c-1.1 0-2 .9-2 2v14h2V3h12V1zm3 4H8c-1.1 0-2 .9-2 2v14c0 1.1.9 2 2 2h11c1.1 0 2-.9 2-2V7c0-1.1-.9-2-2-2zm0 16H8V7h11v14z"
        const xml = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='" + fill + "'><path d='" + path + "'/></svg>"
        return "data:image/svg+xml," + encodeURIComponent(xml)
    }

    function downloadIcon(fill) {
        const path = "M19 9h-4V3H9v6H5l7 7 7-7zM5 18v2h14v-2H5z"
        const xml = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='" + fill + "'><path d='" + path + "'/></svg>"
        return "data:image/svg+xml," + encodeURIComponent(xml)
    }

    function availabilityLabel(index) {
        const b = modal.badges[index]
        if (b === "green") return "Availability: healthy \u2014 click to re-check"
        if (b === "yellow") return "Availability: uncertain \u2014 click to re-check"
        if (b === "red") return "Availability: no confirmation \u2014 click to re-check"
        return "Check availability"
    }

    function resolutionOptions() {
        const order = ["2160p", "1080p", "720p", "480p", "360p"]
        const seen = {}
        for (const r of modal.releases) {
            if (r.resolution && r.resolution !== "unknown") seen[r.resolution] = true
        }
        return order.filter(function (r) { return seen[r] })
    }

    function sourceName(id) {
        const known = { "nyaa": "Nyaa", "nekobt": "nekoBT", "subsplease": "SubsPlease" }
        return known[id] || id
    }

    // The "All" chip, then one per source with how many releases it listed.
    // Empty when there is only one source, where filtering means nothing.
    function sourceOptions() {
        const counts = {}
        for (const r of modal.releases) {
            for (const id of (r.sources || [])) counts[id] = (counts[id] || 0) + 1
        }
        const ids = Object.keys(counts).sort()
        if (ids.length < 2) return []
        return [{ "id": "", "label": "All " + modal.releases.length }].concat(
            ids.map(function (id) {
                return { "id": id, "label": modal.sourceName(id) + " " + counts[id] }
            }))
    }

    function visibleReleases() {
        const needle = modal.releaseQuery.trim().toLowerCase()
        const filtered = modal.releases.filter(function (r) {
            if (modal.sourceFilter !== ""
                && (r.sources || []).indexOf(modal.sourceFilter) < 0) return false
            if (needle !== "" && r.title.toLowerCase().indexOf(needle) < 0) return false
            if (modal.resolutionFilter.length > 0
                && modal.resolutionFilter.indexOf(r.resolution) < 0) return false
            return true
        })
        return modal.sortReleases(filtered)
    }

    function sortReleases(items) {
        const key = modal.releaseSortKey
        if (key === "match") return items

        const desc = modal.releaseSortDesc
        function valueOf(r) {
            if (key === "date") return r.publishedAt
            if (key === "name") return (r.title || "").toLowerCase()
            if (key === "size") return r.sizeBytes
            if (key === "seeders") return r.seeders
            if (key === "leechers") return r.leechers
            return undefined
        }

        return items.slice().sort(function (a, b) {
            const va = valueOf(a)
            const vb = valueOf(b)
            const aMissing = va === undefined || va === null
            const bMissing = vb === undefined || vb === null
            if (aMissing && bMissing) return 0
            if (aMissing) return 1
            if (bMissing) return -1

            let cmp
            if (typeof va === "string" || typeof vb === "string") {
                cmp = String(va).localeCompare(String(vb))
            } else {
                cmp = va - vb
            }
            return desc ? -cmp : cmp
        })
    }

    readonly property var sortColumns: [
        { "key": "match", "label": "Match" },
        { "key": "date", "label": "Date" },
        { "key": "name", "label": "Name" },
        { "key": "size", "label": "Size" },
        { "key": "seeders", "label": "Seeders" },
        { "key": "leechers", "label": "Leechers" }
    ]

    function setSort(key) {
        if (modal.releaseSortKey === key) {
            modal.releaseSortDesc = !modal.releaseSortDesc
            return
        }
        modal.releaseSortKey = key
        modal.releaseSortDesc = key !== "name"
    }

    function sortArrow(key) {
        if (modal.releaseSortKey !== key) return ""
        if (key === "match") return ""
        return modal.releaseSortDesc ? " \u2193" : " \u2191"
    }

    function toggleResolution(r) {
        const next = modal.resolutionFilter.slice()
        const at = next.indexOf(r)
        if (at >= 0) next.splice(at, 1)
        else next.push(r)
        modal.resolutionFilter = next
    }

    function releaseMatchesDownload(release, record) {
        if (record === null || record === undefined) return false
        const releaseTitle = String(release.title || "").trim().toLowerCase()
        const recordTitle = String(record.releaseTitle || "").trim().toLowerCase()
        if (releaseTitle.length > 0 && recordTitle.length > 0
                && releaseTitle === recordTitle) return true
        const magnet = String(record.magnet || "")
        if (magnet.length > 0 && magnet === String(release.magnetUri || "")) return true
        const torrent = String(record.torrentUrl || "")
        if (torrent.length > 0 && torrent === String(release.torrentUrl || "")) return true
        return false
    }

    // `force` skips the backend's cache; the Retry button passes it.
    function search(force) {
        if (!modal.backend || titles.length === 0) return
        // A new search orphans the previous one within this open (the Packs
        // toggle, or Retry).
        modal.searchGeneration += 1
        searching = true
        searched = false
        error = ""
        releases = []
        badges = ({})
        sourceFilter = ""
        failedSources = []
        modal.backend.searchReleases(
            modal.searchTag,
            JSON.stringify(titles),
            episodeNumber,
            absoluteEpisode,
            releaseMode,
            force === true)
    }

    function pickRelease(release) {
        releaseTitle = release.title || ""
        releaseMagnet = release.magnetUri || ""
        error = ""
        searching = true
        modal.requestAdd(release.magnetUri, false)
    }

    function play(idx) {
        if (bottomControls && bottomControls.castActive) bottomControls.stopCast(false)
        if (modal.localPlayback) {
            modal.playLocal(idx)
            return
        }
        if (torrentId < 0) return
        const file = modal.fileByIdx(idx)
        const wasPlaying = modal.stage === "play" && modal.chosenIdx >= 0
            && modal.chosenIdx !== idx
        // A pack open has episode 0 until a file is picked; that pick starts
        // a fresh episode, just like a manual switch or Next Ep.
        const packStart = !wasPlaying
            && (modal.releaseMode === "packs" || modal.episodeNumber <= 0)
        if (wasPlaying || packStart) modal.resumeEligible = false
        if (wasPlaying) modal.finishCurrentEpisode()
        modal.applySelectedEpisode(file, wasPlaying)
        modal.resetEpisodeState()
        if (wasPlaying) modal.stopCurrentFile()
        chosenIdx = idx
        // ONE call: select the file, wait for the engine to accept it, warm
        // both ends, then resolve the URL. See Backend::prepareStream.
        modal.advanceEpisodeLoadFill(0.22, 280)
        backend.prepareStream(torrentId, idx)
    }

    function playLocal(idx) {
        if (bottomControls && bottomControls.castActive) bottomControls.stopCast(false)
        const file = modal.files[idx]
        if (!file) return false
        let path = file.path || ""
        if (path.length === 0 && modal.backend
                && file.recordId !== undefined && file.recordId !== null)
            path = modal.backend.downloadPath(String(file.recordId)) || ""
        if (path.length === 0) {
            modal.chosenIdx = -1
            modal.playingUrl = ""
            modal.stage = "files"
            modal.downloadStatus = "That downloaded file is no longer on disk."
            return false
        }
        modal.localPlayback = true
        const nextIdx = file.idx !== undefined ? file.idx : idx
        const wasPlaying = modal.stage === "play" && modal.chosenIdx >= 0
            && modal.chosenIdx !== nextIdx
        if (wasPlaying) modal.resumeEligible = false
        if (wasPlaying) modal.finishCurrentEpisode()
        modal.resetEpisodeState()
        if (wasPlaying) modal.stopCurrentFile()
        modal.chosenIdx = nextIdx
        modal.episodeNumber = file.episode || 0
        modal.absoluteEpisode = file.episode || 0
        modal.playingUrl = path
        modal.streamResolved = true
        modal.stage = "play"
        modal.advanceEpisodeLoadFill(0.35, 280)
        if (playerLoader.item) modal.loadStream()
        return true
    }

    function fileSubtitle(file) {
        const size = modal.formatSize(file.lengthBytes)
        if (!modal.localPlayback) return size
        const name = file.name || ""
        if (name.length === 0) return size
        return size.length > 0 ? name + " \u00b7 " + size : name
    }

    function togglePause() {
        if (bottomControls && bottomControls.castActive) {
            bottomControls.toggleCastPlayback()
            return
        }
        if (bottomControls && bottomControls.castConnecting) return
        if (modal.localPlayback || torrentId < 0) return
        if (paused) { backend.resumeTorrent(torrentId); paused = false }
        else { backend.pauseTorrent(torrentId); paused = true }
    }

    function stopPlayer() {
        const p = playerLoader.item
        if (p !== null) {
            p.command(["stop"])
            p.command(["quit"])
        }
    }

    // Stop the file being left without tearing down the mpv core, so the next
    // episode can load into the same player.
    function stopCurrentFile() {
        const p = playerLoader.item
        if (p !== null) p.command(["stop"])
    }

    function backToDownloads() {
        if (bottomControls) bottomControls.stopCast(false)
        episodeLoading = false
        nextReleaseOpening = false
        clearNextReleasePlan()
        stopPlayer()
        chosenIdx = -1
        playingUrl = ""
        stage = "files"
    }

    function backToReleases() {
        if (modal.localPlayback) {
            modal.backToDownloads()
            return
        }
        modal.abandonAdd()
        if (bottomControls) bottomControls.stopCast(false)
        episodeLoading = false
        nextReleaseOpening = false
        clearNextReleasePlan()
        stopPlayer()
        if (torrentId >= 0) {
            backend.releaseTorrent(torrentId)
            backend.removeTorrent(torrentId)
            torrentId = -1
        }
        chosenIdx = -1
        files = []
        playingUrl = ""
        progress = null
        searching = false
        error = ""
        stage = "releases"
    }

    function teardown() {
        modal.abandonAdd()
        if (bottomControls) bottomControls.stopCast(false)
        episodeLoading = false
        stopPlayer()
        if (torrentId >= 0) {
            backend.releaseTorrent(torrentId)
            backend.removeTorrent(torrentId)
            torrentId = -1
        }
        playingUrl = ""
        chosenIdx = -1
        files = []
        progress = null
        searching = false
        stage = "releases"
        resumeLast = false
        resumeFileIdx = -1
        directResume = false
        pendingCachedSource = null
        cachedEpisodeOpen = false
        resumeHandled = false
        resumeEligible = false
        resumePromptOpen = false
        resumeSeekTarget = -1
        pendingResume = null
        episodeLoading = false
        nextReleaseOpening = false
        clearNextReleasePlan()
        nextEpisodeDismissed = false
        episodeEnded = false
        episodeCatalogue = ({})
        episodeCatalogueKey = ""
        episodeCatalogueRequested = false
        clearAnimeAvailability()
        localPlayback = false
        subtitleTrackReady = false
    }

    function copyMagnet(release) {
        clipboard.text = release.magnetUri
        clipboard.selectAll()
        clipboard.copy()
        copiedFlash.restart()
    }
    property bool copied: false
    Timer { id: copiedFlash; interval: 1200; onTriggered: modal.copied = false }

    // --- Permanent download ------------------------------------------------
    //
    // The download deliberately does NOT take `modal.torrentId`: that id is what
    // `teardown` removes when the modal closes, and a download must survive the
    // close. The backend adds its own torrent and owns it from then on.

    // --- Include/exclude picker --------------------------------------------
    //
    // A release with several files is a pack, and guessing which episode the
    // reader wants is how they end up with seven. The picker resolves the file
    // list first, then starts the download for exactly what was ticked.
    property var downloadPicker: null
    property var availabilityPopup: null

    function checkAvailability(release) {
        if (!release) return
        if (availabilityPopup === null) {
            availabilityPopup = availabilityPopupComponent.createObject(modal, {
                "backend": modal.backend
            })
        }
        availabilityPopup.check(release)
    }

    Component {
        id: availabilityPopupComponent
        AvailabilityPopup {}
    }

    function openDownloadPicker(release) {
        if (!release || !release.magnetUri) return
        if (downloadPicker === null) {
            downloadPicker = filePickerComponent.createObject(modal, {
                "backend": modal.backend
            })
            // Connected HERE, not with an inline `onAcceptedDownload` handler.
            // `DownloadFilePicker` declares `modal: true` (the Popup property),
            // which shadows this popup's `modal` id for anything inside that
            // component's scope -- so an inline handler's `modal.startDownloadFor`
            // resolved against the boolean `true` and threw "Property
            // 'startDownloadFor' of object true is not a function". A closure
            // created in this function resolves `modal` in THIS scope, where it
            // is still the popup.
            downloadPicker.acceptedDownload.connect(function (pickedRelease, fileIndices) {
                modal.startDownloadFor(pickedRelease, fileIndices)
            })
            // A single-file release never opens the picker, so these are what
            // report its progress. Both are needed: resolving can take a few
            // seconds on a cold swarm, and silence would look like a dead click.
            downloadPicker.resolving.connect(function () {
                modal.downloadStatus = "Checking the release\u2026"
            })
            downloadPicker.failure.connect(function (message) {
                modal.downloadStatus = message
            })
        }
        downloadPicker.openFor(release, modal.episodeNumber, modal.offset())
    }

    function startDownloadFor(release, fileIndices) {
        if (!release || !fileIndices || fileIndices.length === 0) return
        downloadStatus = fileIndices.length > 1
            ? ("Starting " + fileIndices.length + " episodes\u2026")
            : "Starting\u2026"
        backend.startEpisodeDownload(
            modal.animeId,
            modal.animeProvider,
            modal.episodeNumber,
            0,
            modal.downloadTitle(),
            "",
            modal.episodeThumbnail,
            JSON.stringify(release),
            JSON.stringify(fileIndices))
    }

    Component {
        id: filePickerComponent
        DownloadFilePicker {}
    }

    // The title to file the download under. `titles[0]` is the preferred form
    // the backend already resolved for this open; the fallback keeps a
    // download from landing in a folder called "undefined".
    function downloadTitle() {
        for (let i = 0; i < modal.titles.length; i++) {
            if (modal.titles[i]) return modal.titles[i]
        }
        return "Unknown anime"
    }

    Connections {
        target: modal.backend

        function onAnimeReady(json) {
            const parsed = JSON.parse(json)
            if (parsed === null || Number(parsed.id) !== Number(modal.animeId)
                    || (parsed.provider || "anilist") !== (modal.animeProvider || "anilist"))
                return
            const t = parsed.title || {}
            modal.titles = JSON.parse(modal.backend.titleForms(
                t.userPreferred || "", t.english || "", t.romaji || ""))
            modal.episodeThumbnail = parsed.coverImage || ""
            modal.animeBanner = parsed.bannerImage || parsed.coverImage || ""
            modal.animeTitle = t.userPreferred || t.english || t.romaji
                               || modal.downloadTitle()
            const anilistId = (typeof parsed.idAnilist === "number" && parsed.idAnilist > 0)
                ? parsed.idAnilist
                : ((parsed.provider || "anilist") === "anilist" ? parsed.id : 0)
            modal.setAnimeAnilistId(anilistId)
            modal.applyAnimeFacts(parsed)
            modal.ensureEpisodeCatalogue()
            // A resume that opened straight into the player has nothing to
            // search for, even if its metadata reply lands after `resumeLast`
            // was consumed.
            if (!modal.resumeLast && modal.stage !== "play") modal.search()
        }

        function onEpisodesReady(id, provider, json) {
            if (Number(id) !== Number(modal.animeId)
                    || String(provider) !== String(modal.animeProvider)) return
            DetailCache.putEpisodes(modal.episodeKey(), json)
            modal.adoptEpisodeCatalogue(json)
        }

        function onEpisodesFailed(id, provider, message) {
            if (Number(id) !== Number(modal.animeId)
                    || String(provider) !== String(modal.animeProvider)) return
            // Remember that this work's catalogue is unavailable so the card
            // falls back to the poster without reopening the request loop.
            modal.episodeCatalogue = ({})
            modal.episodeCatalogueKey = modal.episodeKey()
            modal.episodeCatalogueRequested = false
            modal.episodeCatalogueInfo = []
            modal.episodeCatalogueAired = 0
            modal.rebuildLastAvailableEpisode()
        }

                function onReleasesReady(tag, json) {
            // A reply for a previous open (or an abandoned search) must be
            // dropped, not painted: it would show the wrong episode's list.
            if (tag !== modal.searchTag) return
            modal.searching = false
            modal.searched = true
            modal.releases = JSON.parse(json) || []
            if (modal.releases.length === 0) {
                modal.error = modal.releaseMode === "packs"
                    ? "No season packs found for this title."
                    : "No episode releases found."
                return
            }
            // Episodes that already sit on disk are read from the store, not
            // the UI: the release the reader kept then comes back here marked,
            // even after a restart. The identity check is specific so an
            // unrelated re-upload is not falsely marked too.
            if (!modal.localPlayback && modal.backend && modal.animeId > 0
                    && modal.releaseMode === "episodes" && modal.episodeNumber > 0) {
                try {
                    const rows = JSON.parse(
                        modal.backend.downloadedForAnime(
                            modal.animeId, modal.animeProvider)) || []
                    const needle = String(modal.episodeNumber)
                    const chosen = rows.filter(function (r) {
                        return r.episode !== undefined && r.episode !== null
                            && String(r.episode) === needle
                    })
                    if (chosen.length === 0) return
                    for (const release of modal.releases) {
                        if (chosen.some(function (r) {
                            return modal.releaseMatchesDownload(release, r)
                        })) {
                            release.downloaded = true
                        }
                    }
                } catch (_) {
                    // A malformed payload must never block a normal search.
                }
            }
            // No automatic probing. It used to fire here for the whole list,
            // which delayed the release list by seconds and, worse, competed
            // with the download for peers and bandwidth. Availability is now
            // checked ON DEMAND: the dot on each release is a button.
            if (modal.autoPlay && modal.releases.length > 0) {
                modal.pickRelease(modal.releases[0])
            }
        }

        function onSourcesFailed(tag, json) {
            if (tag !== modal.searchTag) return
            modal.failedSources = JSON.parse(json) || []
        }

        function onReleasesFailed(tag, message) {
            if (tag !== modal.searchTag) return
            modal.searching = false
            modal.searched = true
            modal.error = message
        }

        function onSimilarNextReady(tag, json) {
            // Ignore replies for an abandoned episode, file or dismissed card.
            if (modal.nextReleaseTag.length === 0
                    || tag !== modal.nextReleaseTag) return
            let release = null
            try { release = JSON.parse(json) } catch (e) { release = null }
            if (release && release.magnetUri) {
                modal.nextReleaseState = "ready"
                modal.nextRelease = release
                if (modal.nextAdvancePending) {
                    modal.nextAdvancePending = false
                    modal.openNextRelease(release)
                }
                return
            }
            modal.nextReleaseState = "unavailable"
            modal.nextRelease = null
            if (modal.nextAdvancePending) {
                modal.nextAdvancePending = false
                modal.openNextEpisodeReleases()
            }
        }

        function onSimilarNextFailed(tag, message) {
            if (modal.nextReleaseTag.length === 0
                    || tag !== modal.nextReleaseTag) return
            modal.nextReleaseState = "unavailable"
            modal.nextRelease = null
            if (modal.nextAdvancePending) {
                modal.nextAdvancePending = false
                modal.openNextEpisodeReleases()
            }
        }

        function onProbeResult(tag, index, badge, combinedScore) {
            if (tag !== modal.searchTag) return
            const next = Object.assign({}, modal.badges)
            next[index] = badge
            modal.badges = next
        }
        function onProbeDone(tag) {
            if (tag !== modal.searchTag) return
            modal.probing = false
        }

        function onTorrentAdded(json) {
            const handle = JSON.parse(json)
            if (handle !== null) {
                if (handle.source !== modal.pendingAddSource) {
                    // Ours but abandoned: drop the torrent. Anyone else's: leave it.
                    if (modal.forgetAbandonedAdd(handle.source)
                            && handle.id !== modal.torrentId
                            && handle.source !== modal.pendingAddSource)
                        modal.backend.removeTorrent(handle.id)
                    return
                }
                modal.pendingAddSource = ""
            }
            modal.searching = false
            const direct = modal.directResume
            const openingNext = modal.nextReleaseOpening

            // Resolving the pre-selected next release. Keep it on the player
            // loading stage and fail back to the normal next-episode release
            // list if the torrent did not arrive or has no file for the
            // episode, rather than dropping to the file chooser.
            if (openingNext) {
                if (handle === null) {
                    modal.fallbackNextReleaseToSearch()
                    return
                }
                modal.torrentId = handle.id
                modal.files = handle.files || []
                modal.resumeLast = false
                modal.directResume = false
                modal.cachedEpisodeOpen = false
                modal.stage = "play"
                modal.advanceEpisodeLoadFill(0.16, 220)
                const picked = modal.backend.pickFile(
                    JSON.stringify(modal.files), modal.episodeNumber, modal.offset())
                if (picked >= 0
                        && modal.nextReleaseFileAcceptable(modal.fileByIdx(picked))) {
                    // Keep the opening flag set until the stream URL resolves
                    // so a later prepareStream failure also falls back to the
                    // normal release list instead of showing a dead player.
                    modal.play(picked)
                } else {
                    modal.fallbackNextReleaseToSearch()
                }
                return
            }

            if (modal.autoPlay && !direct) {
                let best = -1
                let bestSize = -1
                for (const f of modal.files) {
                    if (/\.(mkv|mp4|avi|webm|mov|m4v)$/i.test(f.name)
                        && f.lengthBytes > bestSize) {
                        best = f.idx
                        bestSize = f.lengthBytes
                    }
                }
                if (best >= 0) { modal.play(best); return }
            }
            if (handle === null) {
                if (modal.cachedEpisodeOpen) {
                    modal.fallbackCachedEpisodeToSearch()
                    return
                }
                modal.resumeLast = false
                modal.directResume = false
                modal.episodeLoading = false
                modal.searching = false
                if (direct) modal.stage = "releases"
                return
            }
            modal.torrentId = handle.id
            modal.files = handle.files || []
            if (modal.episodeLoading) modal.advanceEpisodeLoadFill(0.16, 220)
            // Consume the resume flag HERE, before any branch can return.
            //
            // It used to be cleared only on a successful match, so a resume
            // whose remembered file was not in the re-added torrent left it
            // set -- and the NEXT ordinary search then jumped to that stale
            // index instead of calling `pickFile`, parking the reader on the
            // file list with nothing playing.
            const resuming = modal.resumeLast
            modal.resumeLast = false
            // `resumeFileIdx` is a TORRENT file idx, not an array position.
            // Comparing it against `files.length` and indexing with it picked
            // the wrong file (or none) whenever the torrent's indices did not
            // happen to line up with the array order.
            if ((resuming || modal.cachedEpisodeOpen) && modal.resumeFileIdx >= 0) {
                const target = modal.resumeFileIdx
                for (let i = 0; i < modal.files.length; i++) {
                    if (modal.files[i].idx === target) {
                        if (!direct) modal.stage = "files"
                        modal.play(target)
                        return
                    }
                }
            }
            // A cached-pack episode whose file vanished from the metadata is a
            // cache miss, not a chooser: fall back to the normal search.
            if (modal.cachedEpisodeOpen) {
                modal.fallbackCachedEpisodeToSearch()
                return
            }
            // A direct resume that could not find its remembered file (or
            // had no valid index) falls back to the normal chooser.
            if (direct) {
                modal.directResume = false
                modal.episodeLoading = false
            }
            modal.stage = "files"
            // A pack has no episode to match on, and `pickFile(..., 0, ...)`
            // falls through to the first video file -- which would silently
            // play episode 1 of a batch. Leave the reader on the file list to
            // choose.
            if (modal.releaseMode === "packs") return
            const picked = modal.backend.pickFile(
                JSON.stringify(modal.files), modal.episodeNumber, modal.offset())
            if (picked >= 0) modal.play(picked)
        }

        // The backend has already picked the cheapest source that still
        // exists: a finished file on disk, cached `.torrent` metadata, or the
        // remembered magnet. `null` means nothing is remembered, and the only
        // honest answer is a fresh search.
        function onResumeReady(json) {
            if (!modal.resumeLast) return
            const source = JSON.parse(json)
            if (source && source.kind === "local" && source.path) {
                // Played straight off disk: no torrent, so `teardown` has
                // nothing to remove. `playLocal` needs the same file shape the
                // Downloads page hands it.
                modal.resumeLast = false
                modal.searching = false
                modal.localPlayback = true
                modal.files = [{
                    idx: 0,
                    name: modal.downloadTitle(),
                    path: source.path,
                    episode: modal.episodeNumber
                }]
                modal.playLocal(0)
                return
            }
            if (source && source.kind === "torrent" && source.path) {
                modal.resumeFileIdx = (source.fileIdx === undefined
                    || source.fileIdx === null) ? -1 : source.fileIdx
                modal.releaseTitle = source.name || ""
                // The backend now carries the remembered magnet alongside the
                // cached `.torrent` path. Keeping it lets episode 6 be recorded
                // when auto-advance moves off this resumed episode; an older
                // backend without it still resumes, just without re-recording.
                modal.releaseMagnet = source.magnet || ""
                modal.searching = false
                // We already know which file to play. Stay on the player stage
                // with its loading overlay instead of showing the release
                // picker or the pack file list while the cached metadata and
                // stream URL resolve. A stale/missing index still reaches
                // `onTorrentAdded`, which falls back to the file list.
                modal.directResume = true
                modal.episodeLoading = true
                modal.stage = "play"
                modal.advanceEpisodeLoadFill(0.10, 200)
                modal.requestAdd(source.path, true)
                return
            }
            if (source && source.kind === "magnet" && source.magnet) {
                modal.resumeFileIdx = (source.fileIdx === undefined
                    || source.fileIdx === null) ? -1 : source.fileIdx
                modal.releaseMagnet = source.magnet
                modal.releaseTitle = source.name || ""
                modal.searching = false
                // Resolving a remembered magnet is not an indexer search; show
                // the player loading view while the file list resolves.
                modal.directResume = true
                modal.episodeLoading = true
                modal.stage = "play"
                modal.advanceEpisodeLoadFill(0.10, 200)
                modal.requestAdd(source.magnet, false)
                return
            }
            // No exact record for this episode: a previously played pack for
            // the work may still have cached metadata that lists it.
            let cached = null
            if (modal.backend && modal.animeId > 0 && modal.episodeNumber > 0) {
                try {
                    cached = JSON.parse(modal.backend.resolveCachedEpisode(
                        modal.animeId, modal.animeProvider, modal.episodeNumber,
                        modal.offset()))
                } catch (e) {
                    cached = null
                }
            }
            if (modal.beginCachedEpisode(cached)) return
            // Nothing remembered: fall through to a normal search silently, so
            // the reader sees a release list rather than an error about a
            // resume that was never possible.
            modal.resumeLast = false
            modal.directResume = false
            modal.episodeLoading = false
            modal.stage = "releases"
            modal.searching = true
            if (loadedAnimeId !== modal.animeId) {
                loadedAnimeId = modal.animeId
                titles = []
                releases = []
                badges = ({})
                modal.backend.getAnime(modal.animeId, modal.animeProvider)
            }
        }
        function onTorrentAddFailed(message, source) {
            if (source !== modal.pendingAddSource) {
                modal.forgetAbandonedAdd(source)
                return
            }
            modal.pendingAddSource = ""
            if (modal.nextReleaseOpening) {
                modal.fallbackNextReleaseToSearch()
                return
            }
            if (modal.cachedEpisodeOpen) {
                modal.fallbackCachedEpisodeToSearch()
                return
            }
            modal.searching = false
            if (modal.directResume || modal.resumeLast) {
                modal.directResume = false
                modal.resumeLast = false
                modal.episodeLoading = false
                modal.stage = "releases"
            }
            // A download borrowed this add: report it in the toast rather than
            // replacing the release list with an error, which would suggest the
            // whole search failed.
            // A download started from the picker reports through
            // `episodeDownloadFailed`; this handler is only for the play path.
            modal.error = message
        }

        function onStreamUrlReady(torrentId, fileIdx, url) {
            // The id can DIFFER from `modal.torrentId`: the exact disk-space
            // check re-adds the torrent in RAM, which allocates a new id. The
            // file index is the reliable identity here, so match on it and
            // adopt whatever id the backend is actually streaming -- otherwise
            // the teardown below would remove a torrent that no longer exists
            // and leak the live one.
            if (fileIdx !== modal.chosenIdx) return
            if (torrentId !== modal.torrentId) {
                if (!modal.ramFallback) return
                modal.torrentId = torrentId
            }
            modal.playingUrl = url
            modal.streamResolved = true
            modal.stage = "play"
            modal.nextReleaseOpening = false
            modal.directResume = false
            modal.cachedEpisodeOpen = false
            modal.advanceEpisodeLoadFill(0.62, 320)
            modal.backend.holdTorrent(torrentId)
            modal.loadStream()
            if (modal.backend && modal.animeId > 0) {
                // NOT `recordLastPlayed` here: the stream has only just been
                // resolved, so there is no duration and playback may not start
                // at all. The five-second timer writes it once `duration` is
                // real. See `lastPlayedRecorded`.
                //
                // `provider` is REQUIRED. Omitting it made this call throw a
                // TypeError on the arity check, which aborted the rest of this
                // handler -- and this is the only place list progress is ever
                // written, so Continue Watching silently stopped updating
                // (it filters `progress > 0`). The disc kept working because
                // it is fed from the timer below, a different function.
                if (modal.episodeNumber > 0) {
                    modal.backend.setListEntry(
                        modal.animeId, "current", modal.episodeNumber, modal.animeProvider)
                    if (modal.releaseMagnet.length > 0) {
                        // Per-episode: the backend keys on (provider, id, episode)
                        // and derives the info hash from the magnet itself.
                        modal.backend.recordLastRelease(
                            modal.animeId, modal.animeProvider, modal.episodeNumber,
                            modal.releaseMagnet, modal.chosenIdx,
                            modal.fileNameFor(modal.chosenIdx))
                    }
                }
            }
            modal.resumeHandled = false
            if (modal.resumeEligible) modal.requestResume()
        }

        function onStreamingFallback(reason) {
            // Only "lowDiskSpace" exists today; an unknown value still shows
            // the generic note rather than nothing, because the fallback
            // happened either way.
            modal.ramFallback = true
            if (reason !== "lowDiskSpace") {
                console.log("streaming fallback:", reason)
            }
        }

        function onWatchPositionsReady(json) {
            if (!modal.resumeEligible) return
            const all = JSON.parse(json) || {}
            const saved = all[String(modal.animeId)]
            if (!saved) return
            if (saved.episode !== undefined && saved.episode !== null
                    && saved.episode !== modal.episodeNumber) return
            if (modal.resumeHandled) return
            modal.resumeHandled = true
            modal.applyResume(saved)
        }

        function onStreamUrlFailed(message) {
            if (modal.chosenIdx < 0) return   // the reader already backed out
            if (modal.nextReleaseOpening) {
                modal.fallbackNextReleaseToSearch()
                return
            }
            if (modal.cachedEpisodeOpen) {
                modal.fallbackCachedEpisodeToSearch()
                return
            }
            modal.episodeLoading = false
            modal.searching = false
            modal.error = message
            if (modal.directResume) {
                modal.directResume = false
                modal.stage = modal.files.length > 0 ? "files" : "releases"
            }
        }

        function onTorrentStatsReady(json) {
            const next = JSON.parse(json)
            if (next === null) return

            modal.progress = next
            if (modal.episodeLoading && !modal.episodeLoadReady) {
                const frac = modal.fileFraction()
                if (modal.playingUrl.length > 0) {
                    // The stream URL is open and mpv is buffering its first
                    // bytes: fill most of the way, then complete on fileLoaded.
                    modal.advanceEpisodeLoadFill(0.66 + 0.26 * frac, 240)
                } else if (modal.chosenIdx >= 0) {
                    // Preparing/selecting the episode file: fill as pieces land.
                    modal.advanceEpisodeLoadFill(0.24 + 0.34 * frac, 240)
                }
            }
        }

        function onDownloadDone() { modal.downloadStatus = "Saved." }
        function onDownloadFailed(message) { modal.downloadStatus = message }

        // Permanent-download answers. The payload wraps the first record so
        // the toast can name the episode, and reports the pack split: "started"
        // is 0 when nothing could run (the failed answer then carries the
        // reason), otherwise the number of episodes the disk could take.
        function onDownloadStarted(json) {
            const payload = JSON.parse(json)
            if (payload === null || payload.record === null) {
                modal.downloadStatus = "Could not start the download."
                return
            }
            const record = payload.record
            const started = payload.started !== undefined ? payload.started : 1
            const total = payload.total !== undefined ? payload.total : 1
            if (started === 0) return
            if (started < total) {
                modal.downloadStatus = "Downloading " + started + " of " + total
                    + " episodes \u2014 the rest needs more free space\u2026 (see Downloads)"
            } else if (total > 1) {
                modal.downloadStatus = "Downloading " + total
                    + " episodes\u2026 (see Downloads)"
            } else {
                modal.downloadStatus = "Downloading episode " + record.episode
                    + "\u2026 (see Downloads)"
            }
        }

        function onEpisodeDownloadFailed(id, message) {
            modal.downloadStatus = message
        }

        function onClearLogoReady(anilistId, url) {
            // Broadcast to every page/modal; adopt only when the setting is on
            // and this open still belongs to the requested AniList work.
            if (!DisplayPreferences.clearLogos) return
            if (anilistId <= 0 || anilistId !== modal.animeAnilistId) return
            modal.clearLogoPending = false
            const next = url || ""
            if (modal.clearLogoUrl !== next) {
                // Reset readiness BEFORE changing the URL. A cached image can
                // become Ready synchronously on source assignment, and setting
                // this afterwards would clobber that back to false.
                modal.clearLogoReady = false
                modal.clearLogoFailed = false
                modal.clearLogoUrl = next
            } else if (next === "") {
                modal.clearLogoReady = false
                modal.clearLogoFailed = false
            }
            modal.logoResolvedForSplash()
        }
    }

    // Keep the loading splash in step when the setting is toggled while an
    // episode is open, exactly like DetailPage does for the hero.
    Connections {
        target: DisplayPreferences
        function onClearLogosChanged() {
            if (!DisplayPreferences.clearLogos) {
                modal.clearLogoReady = false
                modal.clearLogoFailed = false
                modal.clearLogoPending = false
                modal.clearLogoUrl = ""
                modal.clearLogoRequestedFor = 0
            } else {
                modal.clearLogoRequestedFor = 0
                modal.loadClearLogo()
            }
        }
    }

    // A one-line answer for the download button. Lives beside the stage, not in
    // the release list, so a reply still shows after the list has scrolled.
    // Cleared on a timer rather than on the next click, because the message
    // ("that release has several files...") is worth reading.
    property string downloadStatus: ""
    // Hovering the toast pauses the countdown: the "see Downloads" link is
    // easy to hit while a six second timer is running.
    property bool downloadStatusHovered: false
    Timer {
        id: downloadStatusTimer
        interval: 6000
        onTriggered: {
            if (!modal.downloadStatusHovered) modal.downloadStatus = ""
            else downloadStatusTimer.restart()
        }
    }
    onDownloadStatusChanged: {
        if (modal.downloadStatus !== "") downloadStatusTimer.restart()
    }

    Timer {
        interval: 500
        running: modal.torrentId >= 0
        repeat: true
        onTriggered: modal.backend.getTorrentStats(modal.torrentId)
    }

    background: Rectangle {
        radius: modal.fullscreen ? 0 : 8
        color: modal.stage === "play" ? "#000000" : Theme.glassFillStrong
        border.width: modal.stage === "play" ? 0 : 1
        border.color: Theme.glassBorder
    }

    contentItem: Item {
        anchors.fill: parent

        // Download feedback, floating over the release list's bottom edge so it
        // never reflows the list the reader is scanning. Hovering holds the
        // toast open and darkens it: the reader is aiming at the link.
        Rectangle {
            id: downloadToast
            anchors.horizontalCenter: parent.horizontalCenter
            anchors.bottom: parent.bottom
            anchors.bottomMargin: 16
            visible: modal.downloadStatus !== ""
            z: 40
            radius: 8
            color: statusHover.hovered ? Theme.glassFillHoverStrong : Theme.glassFillHover
            border.width: 1
            border.color: Theme.glassBorder
            implicitWidth: statusText.implicitWidth + 28
            implicitHeight: statusText.implicitHeight + 16
            HoverHandler {
                id: statusHover
                onHoveredChanged: modal.downloadStatusHovered = statusHover.hovered
            }
            MouseArea {
                anchors.fill: parent
                acceptedButtons: Qt.NoButton
                hoverEnabled: true
                cursorShape: statusText.hoveredLink ? Qt.PointingHandCursor : Qt.ArrowCursor
            }
            Text {
                id: statusText
                anchors.centerIn: parent
                width: Math.min(implicitWidth, 520)
                textFormat: Text.StyledText
                text: {
                    const status = modal.downloadStatus
                    const marker = " (see Downloads)"
                    if (!status.endsWith(marker)) return status
                    return status.slice(0, status.length - marker.length)
                        .replace(/&/g, "&amp;").replace(/</g, "&lt;")
                        .replace(/>/g, "&gt;")
                        + " (<a href=\"downloads\">see Downloads</a>)"
                }
                linkColor: statusText.hoveredLink ? Theme.ink : Theme.accent
                onLinkActivated: {
                    modal.close()
                    modal.openDownloadsPage()
                }
                color: Theme.ink
                font.pixelSize: 12
                wrapMode: Text.WordWrap
            }
        }

        ColumnLayout {
            anchors.fill: parent
            spacing: 0

            // --- Window Header -----------------------------------
            Item {
                id: windowHeader
                Layout.fillWidth: true
                Layout.preferredHeight: visible ? 84 : 0
                visible: !modal.fullscreen && modal.stage !== "play"

                HoverHandler { id: windowHeaderHover }

                RowLayout {
                    anchors.fill: parent
                    anchors.leftMargin: 20
                    anchors.rightMargin: 16
                    spacing: 16

                    Rectangle {
                        Layout.preferredWidth: 110
                        Layout.preferredHeight: 60
                        Layout.alignment: Qt.AlignVCenter
                        radius: 8
                        color: Theme.glassFillSubtle
                        clip: true

                        Image {
                            anchors.fill: parent
                            source: modal.episodeThumbnail
                            fillMode: Image.PreserveAspectCrop
                            asynchronous: true
                        }
                    }

                    ColumnLayout {
                        Layout.fillWidth: true
                        Layout.alignment: Qt.AlignVCenter
                        spacing: 2

                        Text {
                            // A pack search has no episode, so naming one
                            // would read as "EPISODE 0".
                            text: modal.localPlayback
                                ? "DOWNLOADED EPISODES"
                                : (modal.releaseMode === "packs"
                                    ? "SEASON PACKS"
                                    : ("EPISODE " + modal.episodeNumber))
                            color: Theme.accent
                            font.pixelSize: 11
                            font.bold: true
                            font.letterSpacing: 1.2
                        }
                        Item {
                            id: headerTitleClip
                            Layout.fillWidth: true
                            Layout.preferredHeight: headerTitleText.implicitHeight
                            clip: true

                            readonly property real overflow: Math.max(
                                0, headerTitleText.implicitWidth - width)
                            readonly property bool scrolling: overflow > 0.5
                            property real scrollOffset: 0
                            property bool marqueeReady: false

                            function syncMarquee() {
                                if (!marqueeReady) return
                                headerTitleMarquee.stop()
                                headerTitleClip.scrollOffset = 0
                                if (headerTitleClip.scrolling
                                        && windowHeader.visible && modal.opened)
                                    headerTitleMarquee.start()
                            }

                            onOverflowChanged: syncMarquee()
                            Component.onCompleted: {
                                marqueeReady = true
                                syncMarquee()
                            }

                            Connections {
                                target: windowHeader
                                function onVisibleChanged() {
                                    headerTitleClip.syncMarquee()
                                }
                            }

                            Connections {
                                target: modal
                                function onOpenedChanged() {
                                    headerTitleClip.syncMarquee()
                                }
                            }

                            Text {
                                id: headerTitleText
                                x: -headerTitleClip.scrollOffset
                                anchors.verticalCenter: parent.verticalCenter
                                text: modal.playerHeading
                                color: Theme.ink
                                font.pixelSize: 18
                                font.bold: true
                                wrapMode: Text.NoWrap
                                onTextChanged: headerTitleClip.syncMarquee()
                            }

                            // Marquee for long headings: pause, scroll left to
                            // reveal the end, pause, then jump back and repeat.
                            SequentialAnimation {
                                id: headerTitleMarquee
                                loops: Animation.Infinite

                                PauseAnimation { duration: 900 }
                                NumberAnimation {
                                    target: headerTitleClip
                                    property: "scrollOffset"
                                    from: 0
                                    to: headerTitleClip.overflow
                                    duration: Math.max(
                                        1200, headerTitleClip.overflow / 0.045)
                                    easing.type: Easing.Linear
                                }
                                PauseAnimation { duration: 900 }
                                ScriptAction { script: {
                                    headerTitleClip.scrollOffset = 0
                                } }
                            }
                        }
                    }

                    Rectangle {
                        Layout.alignment: Qt.AlignTop | Qt.AlignRight
                        Layout.topMargin: 14
                        width: 30
                        height: 30
                        radius: 8
                        color: closeMouse.containsMouse ? Theme.glassFillHover : "transparent"
                        border.width: 1
                        border.color: Theme.glassBorder

                        PlayerIcon {
                            anchors.centerIn: parent
                            kind: "close"
                            color: Theme.inkMuted
                            width: 14; height: 14
                        }
                        MouseArea {
                            id: closeMouse
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: modal.close()
                        }
                    }
                }
            }

            // --- Body Area -----------------------------------------------
            Item {
                Layout.fillWidth: true
                Layout.fillHeight: true

                // ===== Releases Stage ====================================
                ColumnLayout {
                    anchors.fill: parent
                    anchors.leftMargin: 20
                    anchors.rightMargin: 20
                    visible: modal.stage === "releases"
                    spacing: 12

                    RowLayout {
                        Layout.fillWidth: true
                        Text {
                            text: "AVAILABLE RELEASES"
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            font.bold: true
                            font.letterSpacing: 1.2
                        }
                        Item { Layout.fillWidth: true }
                        Rectangle {
                            width: 150
                            height: 30
                            radius: 8
                            color: Theme.glassFillSubtle
                            border.width: 1
                            border.color: Theme.glassBorder

                            Rectangle {
                                width: parent.width / 2 - 4
                                height: parent.height - 6
                                y: 3
                                x: modal.releaseMode === "packs" ? parent.width / 2 : 3
                                radius: 6
                                color: Theme.accent
                                Behavior on x { NumberAnimation { duration: 150 } }
                            }
                            Row {
                                anchors.fill: parent
                                Repeater {
                                    model: [
                                        { "value": "episodes", "label": "Episodes" },
                                        { "value": "packs", "label": "Packs" }
                                    ]
                                    delegate: Item {
                                        required property var modelData
                                        width: 75
                                        height: 30
                                        Text {
                                            anchors.centerIn: parent
                                            text: modelData.label
                                            color: modal.releaseMode === modelData.value ? "white" : Theme.inkMuted
                                            font.pixelSize: 11
                                            font.bold: true
                                        }
                                        MouseArea {
                                            anchors.fill: parent
                                            // An episode search needs an episode; a
                                            // packs-only open has none, so the
                                            // Episodes tab stays inert.
                                            enabled: !(modelData.value === "episodes"
                                                && modal.episodeNumber <= 0)
                                            cursorShape: enabled
                                                ? Qt.PointingHandCursor : Qt.ArrowCursor
                                            onClicked: {
                                                if (modal.releaseMode === modelData.value) return
                                                modal.releaseMode = modelData.value
                                                modal.search()
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }

                    ErrorState {
                        Layout.fillWidth: true
                        Layout.preferredHeight: implicitHeight
                        visible: modal.searching
                        compact: true
                        kind: "loading"
                        showActions: false
                        title: "Searching indexers\u2026"
                        message: ""
                        artWidth: 96
                    }

                    // Only in the releases stage: `error` is shared with
                    // file/stream failures, and Retry means nothing there. An
                    // empty result set counts as a failed search, so either way
                    // the primary button forces a real search.
                    Rectangle {
                        Layout.fillWidth: true
                        visible: modal.stage === "releases" && !modal.searching
                            && modal.failedSources.length > 0
                        implicitHeight: failedRow.implicitHeight + 14
                        radius: 8
                        color: "#26f5a524"
                        border.width: 1
                        border.color: "#80f5a524"

                        RowLayout {
                            id: failedRow
                            anchors.fill: parent
                            anchors.leftMargin: 10
                            anchors.rightMargin: 10
                            spacing: 10

                            Text {
                                Layout.fillWidth: true
                                text: modal.failedSources.map(modal.sourceName).join(", ")
                                    + " did not answer."
                                color: Theme.ink
                                font.pixelSize: 12
                                wrapMode: Text.WordWrap
                            }
                            Text {
                                text: "Retry"
                                color: Theme.accent
                                font.pixelSize: 12
                                font.bold: true
                                MouseArea {
                                    anchors.fill: parent
                                    anchors.margins: -8
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: modal.search(true)
                                }
                            }
                        }
                    }

                    ErrorState {
                        // A search that found nothing is not a failure: `kind`
                        // is left to `failureMessage`, which maps "No ... found"
                        // onto the not-found fox rather than the error one.
                        readonly property bool noHits:
                            modal.error.toLowerCase().indexOf("no ") === 0

                        Layout.fillWidth: true
                        visible: modal.stage === "releases" && !modal.searching
                            && modal.searched
                            && (modal.error !== "" || modal.releases.length === 0)
                        compact: true
                        artWidth: 96
                        kind: modal.error !== "" ? "" : "sleeping"
                        failureMessage: modal.error
                        title: noHits
                            ? (modal.releaseMode === "packs"
                                ? "No season packs found" : "No releases found")
                            : ""
                        message: noHits
                            ? "Nothing on the indexers matched. Try another search."
                            : ""
                        primaryText: modal.probing ? "" : "Retry"
                        showActions: !modal.probing
                        onPrimaryClicked: modal.search(true)
                    }

                    ColumnLayout {
                        Layout.fillWidth: true
                        visible: !modal.searching && modal.releases.length > 0
                        spacing: 8

                        TextField {
                            id: releaseFilter
                            Layout.fillWidth: true
                            placeholderText: "Filter releases\u2026"
                            color: Theme.ink
                            placeholderTextColor: Theme.inkFaint
                            font.pixelSize: 12
                            background: Rectangle {
                                radius: 8; color: Theme.glassFillSubtle; border.width: 1
                                border.color: releaseFilter.activeFocus ? Theme.accent : Theme.glassBorder
                            }
                            onTextChanged: modal.releaseQuery = text
                        }

                        Flow {
                            Layout.fillWidth: true
                            Layout.preferredHeight: childrenRect.height
                            visible: sourceChips.count > 0
                            spacing: 6
                            Repeater {
                                id: sourceChips
                                model: modal.sourceOptions()
                                delegate: Rectangle {
                                    required property var modelData
                                    readonly property bool active: modal.sourceFilter === modelData.id
                                    radius: 12
                                    color: active ? Theme.accent : Theme.glassFillSubtle
                                    border.width: 1
                                    border.color: active ? Theme.accent : Theme.glassBorder
                                    implicitWidth: sourceLabel.implicitWidth + 22
                                    implicitHeight: 24

                                    Text {
                                        id: sourceLabel
                                        anchors.centerIn: parent
                                        text: modelData.label
                                        color: active ? "white" : Theme.inkMuted
                                        font.pixelSize: 11
                                    }
                                    MouseArea {
                                        anchors.fill: parent
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: modal.sourceFilter = modelData.id
                                    }
                                }
                            }
                        }

                        Flow {
                            Layout.fillWidth: true
                            Layout.preferredHeight: childrenRect.height
                            spacing: 6
                            Repeater {
                                model: modal.resolutionOptions()
                                delegate: Rectangle {
                                    required property string modelData
                                    radius: 6
                                    color: modal.resolutionFilter.indexOf(modelData) >= 0
                                        ? Theme.accent : Theme.glassFillSubtle
                                    border.width: 1
                                    border.color: modal.resolutionFilter.indexOf(modelData) >= 0
                                        ? Theme.accent : Theme.glassBorder
                                    implicitWidth: resLabel.implicitWidth + 20
                                    implicitHeight: 24

                                    Text {
                                        id: resLabel
                                        anchors.centerIn: parent
                                        text: modelData
                                        color: modal.resolutionFilter.indexOf(modelData) >= 0
                                            ? "white" : Theme.inkMuted
                                        font.pixelSize: 11
                                    }
                                    MouseArea {
                                        anchors.fill: parent
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: modal.toggleResolution(modelData)
                                    }
                                }
                            }
                        }
                    }

                    RowLayout {
                        Layout.fillWidth: true
                        Layout.topMargin: 2
                        spacing: 14
                        visible: !modal.searching && modal.releases.length > 0

                        Text {
                            text: "SORT"
                            color: Theme.inkFaint
                            font.pixelSize: 9
                            font.bold: true
                            font.letterSpacing: 1.1
                        }

                        Repeater {
                            model: modal.sortColumns

                            delegate: Text {
                                required property var modelData
                                readonly property bool active: modal.releaseSortKey === modelData.key

                                text: modelData.label + modal.sortArrow(modelData.key)
                                color: active ? Theme.accent : Theme.inkMuted
                                font.pixelSize: 10
                                font.bold: active

                                MouseArea {
                                    anchors.fill: parent
                                    anchors.margins: -4
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: modal.setSort(modelData.key)
                                }
                            }
                        }

                        Item { Layout.fillWidth: true }
                    }

                    ListView {
                        Layout.fillWidth: true
                        Layout.fillHeight: true
                        visible: !modal.searching && modal.releases.length > 0
                        clip: true
                        spacing: 8
                        model: modal.visibleReleases()

                        delegate: GlassPanel {
                            id: releaseCard
                            required property var modelData
                            readonly property int realIndex: modal.releases.indexOf(modelData)
                            readonly property bool downloaded: modelData.downloaded === true

                            width: ListView.view.width
                            height: 52
                            interactive: true
                            strong: true

                            border.color: releaseCard.downloaded
                                ? Theme.healthGreen
                                : (interactive && releaseMouse.containsMouse
                                    ? Theme.accent
                                    : Theme.glassBorder)

                            // Card-level click trigger placed FIRST so child MouseAreas take precedence
                            MouseArea {
                                id: releaseMouse
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: modal.pickRelease(modelData)
                            }

                            RowLayout {
                                anchors.fill: parent
                                anchors.leftMargin: 12
                                anchors.rightMargin: 10
                                spacing: 10

                                Rectangle {
                                    id: downloadedMark
                                    Layout.alignment: Qt.AlignVCenter
                                    implicitWidth: downloadedMarkText.implicitWidth + 12
                                    implicitHeight: 18
                                    radius: 5
                                    visible: releaseCard.downloaded
                                    color: releaseCard.downloaded ? Theme.glassFillHover : "transparent" 
                                    border.color: Theme.healthGreen
                                    Text {
                                        id: downloadedMarkText
                                        anchors.centerIn: parent
                                        text: "Downloaded"
                                        color: Theme.healthGreen
                                        font.pixelSize: 9
                                        font.weight: Font.DemiBold
                                    }
                                }

                                Item {
                                    id: availabilityButton
                                    Layout.alignment: Qt.AlignVCenter
                                    implicitWidth: 28
                                    implicitHeight: 28

                                    readonly property color statusColor: modal.badgeColor(realIndex)
                                    readonly property bool hovered: availabilityMouse.containsMouse

                                    // Soft halo that blooms out on hover, so the
                                    // control reads as a button rather than a
                                    // status dot.
                                    Rectangle {
                                        anchors.centerIn: parent
                                        width: 28; height: 28; radius: 14
                                        color: "transparent"
                                        border.width: 1
                                        border.color: availabilityButton.statusColor
                                        opacity: availabilityButton.hovered ? 0.35 : 0
                                        scale: availabilityButton.hovered ? 1.35 : 1
                                        Behavior on opacity {
                                            NumberAnimation { duration: Theme.animationsEnabled ? 160 : 0 }
                                        }
                                        Behavior on scale {
                                            NumberAnimation { duration: Theme.animationsEnabled ? 220 : 0; easing.type: Easing.OutCubic }
                                        }
                                    }

                                    Rectangle {
                                        anchors.fill: parent
                                        radius: width / 2
                                        color: availabilityButton.hovered ? Theme.glassFillHover : "transparent"
                                        border.width: 1
                                        border.color: availabilityButton.hovered
                                            ? availabilityButton.statusColor
                                            : Theme.glassBorder
                                        scale: availabilityButton.hovered ? 1.08 : 1

                                        Behavior on color {
                                            ColorAnimation { duration: Theme.animationsEnabled ? 140 : 0 }
                                        }
                                        Behavior on border.color {
                                            ColorAnimation { duration: Theme.animationsEnabled ? 140 : 0 }
                                        }
                                        Behavior on scale {
                                            NumberAnimation { duration: Theme.animationsEnabled ? 160 : 0; easing.type: Easing.OutCubic }
                                        }

                                        Image {
                                            anchors.centerIn: parent
                                            width: 15
                                            height: 15
                                            fillMode: Image.PreserveAspectFit
                                            smooth: true
                                            source: modal.availabilityIcon(
                                                Theme.hex(availabilityButton.statusColor))
                                            opacity: availabilityButton.hovered ? 1 : 0.8
                                            Behavior on opacity {
                                                NumberAnimation { duration: Theme.animationsEnabled ? 140 : 0 }
                                            }
                                        }
                                    }

                                    // The release card still opens on its main
                                    // surface click. This separate child target
                                    // means checking availability does not also
                                    // select the release.
                                    MouseArea {
                                        id: availabilityMouse
                                        anchors.fill: parent
                                        hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: {
                                            mouse.accepted = true
                                            modal.checkAvailability(modelData)
                                        }
                                        ToolTip.visible: containsMouse
                                        ToolTip.text: modal.availabilityLabel(realIndex)
                                        ToolTip.delay: 300
                                    }
                                }

                                ColumnLayout {
                                    Layout.fillWidth: true
                                    spacing: 3
                                    Text {
                                        Layout.fillWidth: true
                                        text: modelData.title
                                        color: Theme.ink
                                        font.pixelSize: 12
                                        elide: Text.ElideRight
                                    }
                                    Row {
                                        spacing: 6
                                        // Best match, then where it was listed.
                                        Repeater {
                                            model: (modal.releases.length > 0
                                                && releaseCard.modelData.magnetUri === modal.releases[0].magnetUri
                                                ? ["Best match"] : [])
                                                .concat((releaseCard.modelData.sources || [])
                                                    .map(modal.sourceName))
                                            delegate: Rectangle {
                                                required property string modelData
                                                radius: 5
                                                color: modelData === "Best match"
                                                    ? Theme.accent : "transparent"
                                                border.width: 1
                                                border.color: Theme.accent
                                                implicitWidth: tagText.implicitWidth + 12
                                                implicitHeight: 18
                                                Text {
                                                    id: tagText
                                                    anchors.centerIn: parent
                                                    text: modelData
                                                    color: modelData === "Best match"
                                                        ? "white" : Theme.ink
                                                    font.pixelSize: 10
                                                }
                                            }
                                        }
                                        Repeater {
                                            model: {
                                                const out = []
                                                if (modelData.resolution && modelData.resolution !== "unknown")
                                                    out.push(modelData.resolution)
                                                if (modelData.source && modelData.source !== "unknown")
                                                    out.push(modelData.source)
                                                if (modelData.seeders !== undefined && modelData.seeders !== null)
                                                    out.push(modelData.seeders + " seeders")
                                                // Leechers sit beside seeders so the
                                                // row shows both numbers the SORT
                                                // row can order by.
                                                if (modelData.leechers !== undefined && modelData.leechers !== null)
                                                    out.push(modelData.leechers + " leechers")
                                                if (modelData.sizeBytes)
                                                    out.push(modal.formatSize(modelData.sizeBytes))
                                                return out
                                            }
                                            delegate: Rectangle {
                                                required property string modelData
                                                radius: 5
                                                color: Theme.glassFillHover
                                                border.width: 1
                                                border.color: Theme.glassBorder
                                                implicitWidth: chipText.implicitWidth + 12
                                                implicitHeight: 18
                                                Text {
                                                    id: chipText
                                                    anchors.centerIn: parent
                                                    text: modelData
                                                    color: Theme.inkMuted
                                                    font.pixelSize: 10
                                                }
                                            }
                                        }
                                    }
                                }

                                // --- Copy Magnet Button ---
                                Rectangle {
                                    Layout.alignment: Qt.AlignVCenter
                                    width: 28; height: 28; radius: 6
                                    color: copyMouse.containsMouse ? Theme.glassFillHover : "transparent"
                                    border.width: 1
                                    border.color: Theme.glassBorder
                                    z: 5

                                    Image {
                                        anchors.centerIn: parent
                                        width: 13; height: 13
                                        fillMode: Image.PreserveAspectFit
                                        smooth: true
                                        source: modal.copyIcon(
                                            Theme.hex(copyMouse.containsMouse ? Theme.accent : Theme.inkMuted))
                                        opacity: copyMouse.containsMouse ? 1 : 0.8
                                    }

                                    MouseArea {
                                        id: copyMouse
                                        anchors.fill: parent
                                        hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: modal.copyMagnet(modelData)
                                        ToolTip.visible: containsMouse
                                        ToolTip.text: "Copy magnet link"
                                        ToolTip.delay: 300
                                    }
                                }

                                // --- Download Button ---
                                Rectangle {
                                    Layout.alignment: Qt.AlignVCenter
                                    width: 28; height: 28; radius: 6
                                    color: saveMouse.containsMouse ? Theme.glassFillHover : "transparent"
                                    border.width: 1
                                    border.color: Theme.glassBorder
                                    z: 5

                                    Image {
                                        anchors.centerIn: parent
                                        width: 14; height: 14
                                        fillMode: Image.PreserveAspectFit
                                        smooth: true
                                        source: modal.downloadIcon(
                                            Theme.hex(saveMouse.containsMouse ? Theme.accent : Theme.inkMuted))
                                        opacity: saveMouse.containsMouse ? 1 : 0.8
                                    }

                                    MouseArea {
                                        id: saveMouse
                                        anchors.fill: parent
                                        hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: modal.openDownloadPicker(modelData)
                                        ToolTip.visible: containsMouse
                                        ToolTip.text: "Download"
                                        ToolTip.delay: 300
                                    }
                                }
                            }
                        }
                    }
                }

                // ===== Files & Playback Stage ============================
                ColumnLayout {
                    anchors.fill: parent
                    anchors.leftMargin: modal.fullscreen || modal.stage === "play" ? 0 : 20
                    anchors.rightMargin: modal.fullscreen || modal.stage === "play" ? 0 : 20
                    visible: modal.stage === "files" || modal.stage === "play"
                    spacing: 12

                    Item {
                        id: playerViewport
                        Layout.fillWidth: true
                        Layout.fillHeight: true
                        visible: modal.stage === "play"
                        clip: true

                        Loader {
                            id: playerLoader
                            anchors.fill: parent
                            active: modal.stage === "play"
                            sourceComponent: playerComponent
                            onLoaded: {
                                modal.subtitleTrackReady = false
                                modal.applySubtitleStyle()
                                modal.loadStream()
                                modal.applySubMargin()
                            }
                        }

                        CastingOverlay {
                            anchors.fill: parent
                            z: 5
                            enabled: modal.stage === "play"
                                     && (bottomControls.castActive || bottomControls.castConnecting)
                            visible: modal.stage === "play"
                                     && (bottomControls.castActive || bottomControls.castConnecting)
                            banner: modal.animeBanner
                            cover: modal.episodeThumbnail
                            animeTitle: modal.animeTitle
                            episodeTitle: {
                                const parts = []
                                if (modal.episodeNumber > 0)
                                    parts.push("Episode " + modal.episodeNumber)
                                const title = modal.releaseTitle.length > 0
                                            ? modal.releaseTitle : modal.chosenFileName()
                                if (title.length > 0) parts.push(title)
                                return parts.join(" \u00b7 ")
                            }
                            deviceName: bottomControls.castDeviceName
                            connecting: bottomControls.castConnecting
                            busy: bottomControls.castBusy
                            paused: bottomControls.castActive && bottomControls.castPaused
                            controllable: bottomControls.castActive
                            position: bottomControls.pos()
                            duration: bottomControls.dur()
                            error: bottomControls.castError
                            onTogglePlayback: bottomControls.toggleCastPlayback()
                            onSeekTo: (seconds) => bottomControls.seekTo(seconds)
                            onSeekBy: (delta) => bottomControls.seekBy(delta)
                            onStopCast: bottomControls.stopCast()
                            onCancelCast: bottomControls.stopCast(false)
                        }

                        // A stream that dies mid-playback (HTTP body error)
                        // used to leave a silent black frame. Reload it at the
                        // last playhead; a fresh episode resets the counter.
                        // A torrent the ENGINE gave up on (fatal write error,
                        // full disk) is never coming back -- every reload
                        // just fetches HTTP 500 -- so the budget is not spent
                        // on it and the banner explains why playback stopped.
                        Connections {
                            target: playerLoader.item
                            function onStateChanged() {
                                const p = playerLoader.item
                                if (p && !modal.episodeLoading && (p.position || 0) > 0) {
                                    modal.lastPlayhead = p.position
                                    modal.maybePrefetchNextEpisode()
                                }
                            }
                            function onFileLoaded() {
                                modal.subtitleTrackReady = true
                                modal.applySubtitleStyle()
                                modal.episodeEnded = false
                                if (modal.episodeLoading && !modal.episodeLoadReady) {
                                    modal.episodeLoadReady = true
                                    modal.advanceEpisodeLoadFill(1.0, 300)
                                    splashGraceTimer.restart()
                                    if (!modal.clearLogoWaiting)
                                        splashReadyTimer.restart()
                                }
                            }
                            function onEndFile(reason, error) {
                                if (reason === "eof") {
                                    if (modal.episodeLoading) return
                                    if (modal.stage !== "play"
                                            || modal.playingUrl.length === 0) return
                                    if (bottomControls && bottomControls.castActive) return
                                    modal.episodeEnded = true
                                    if (modal.hasNextEpisode && modal.autoPlayNext
                                            && !modal.nextEpisodeDismissed)
                                        modal.advanceEpisode(1)
                                    return
                                }
                                if (reason !== "error") return
                                if (modal.episodeLoading) modal.episodeLoading = false
                                if (modal.localPlayback || modal.playingUrl.length === 0) return
                                if (playerLoader.item === null) return
                                if (modal.engineError !== "") return
                                if (modal.reloadAttempts >= modal.reloadAttemptsMax) {
                                    console.warn("stream died and reload attempts are exhausted:",
                                                 error)
                                    return
                                }
                                modal.reloadAttempts++
                                console.warn("stream died mid-playback, reloading at",
                                             modal.lastPlayhead.toFixed(1) + "s:", error)
                                modal.subtitleTrackReady = false
                                modal.applySubtitleStyle()
                                playerLoader.item.command(["loadfile", modal.playingUrl, "replace"])
                                if (modal.lastPlayhead > 0)
                                    modal.reloadSeekTarget = modal.lastPlayhead
                            }
                        }

                        // Shown when the torrent engine reported a fatal error
                        // while this stream was up -- a full disk being the
                        // usual cause. Pinned like the RAM-fallback note.
                        Rectangle {
                            anchors.top: parent.top
                            anchors.horizontalCenter: parent.horizontalCenter
                            anchors.topMargin: modal.chromeVisible ? 70 : 14
                            z: 20
                            visible: modal.stage === "play"
                                && !modal.localPlayback
                                && modal.engineError !== ""
                            width: engineErrorNote.implicitWidth + 24
                            height: engineErrorNote.implicitHeight + 14
                            radius: height / 2
                            color: "#f23a0d12"

                            Text {
                                id: engineErrorNote
                                anchors.centerIn: parent
                                text: {
                                    if (!modal.engineErrorDiskFull)
                                        return "Playback stopped \u2014 " + modal.engineError
                                    return "Playback stopped \u2014 the disk is full"
                                }
                                color: Theme.onArtwork
                                font.pixelSize: 11
                            }
                        }

                        // Shown only when the disk was too full and playback
                        // went to RAM instead. Pinned to the top of the video
                        // so it does not fight the controls at the bottom.
                        Rectangle {
                            anchors.top: parent.top
                            anchors.horizontalCenter: parent.horizontalCenter
                            anchors.topMargin: modal.chromeVisible ? 70 : 14
                            z: 20
                            visible: modal.ramFallback && modal.stage === "play"
                            width: fallbackNote.implicitWidth + 24
                            height: fallbackNote.implicitHeight + 14
                            radius: height / 2
                            color: Theme.playerPanel

                            Text {
                                id: fallbackNote
                                anchors.centerIn: parent
                                text: "Low disk space \u2014 streaming from RAM this time"
                                color: Theme.onArtwork
                                font.pixelSize: 11
                            }
                        }

                        MouseArea {
                            id: viewportMouseArea
                            anchors.fill: parent
                            hoverEnabled: true
                            acceptedButtons: Qt.LeftButton | Qt.RightButton
                            cursorShape: (modal.stage === "play" && !modal.chromeVisible) ? Qt.BlankCursor : Qt.ArrowCursor
                            // Qt re-sends hover events with the SAME coordinates
                            // whenever an item (OSD, bars) appears or vanishes
                            // under the cursor. Only a real move wakes the UI.
                            property real lastX: -1
                            property real lastY: -1
                            onPositionChanged: function (mouse) {
                                if (Math.abs(mouse.x - lastX) < 3 && Math.abs(mouse.y - lastY) < 3) return
                                lastX = mouse.x
                                lastY = mouse.y
                                modal.wakeChrome()
                            }
                            onClicked: function (mouse) {
                                if (mouse.button === Qt.RightButton) {
                                    // The settings card already owns the
                                    // foreground; its backdrop handles this.
                                    if (modal.settingsOpen) return
                                    // Right-click opens Player settings on the
                                    // tab that holds the timecode format. The
                                    // HUD pills cannot host it: moving the
                                    // mouse to them hides the HUD before a
                                    // click lands.
                                    bottomControls.closeChapterMenu()
                                    modal.wakeChrome()
                                    settingsCard.tab = "playback"
                                    modal.settingsOpen = true
                                    return
                                }
                                // Click-to-pause must not reveal the UI.
                                bottomControls.closeChapterMenu()
                                if (bottomControls.castActive) {
                                    bottomControls.toggleCastPlayback()
                                } else if (playerLoader.item) {
                                    playerLoader.item.command(["cycle", "pause"])
                                }
                            }

                            // Wheel over the video adjusts the volume. It is a
                            // plain mpv property, so it survives track and file
                            // changes and stays in step with the slider in
                            // PlayerControls.
                            onWheel: function (wheel) {
                                if (modal.stage !== "play") return
                                const notches = wheel.angleDelta.y / 120
                                if (notches === 0) return

                                if (bottomControls && bottomControls.castViewActive) {
                                    wheel.accepted = true
                                    return
                                }
                                if (!playerLoader.item) return

                                const cur = playerLoader.item.volume
                                const next = Math.max(0, Math.min(200, cur + notches * 5))
                                playerLoader.item.setProperty("volume", String(Math.round(next)))
                                // Wheeling up a muted player should give sound
                                // back, not silently stay muted.
                                if (next > 0 && playerLoader.item.muted)
                                    playerLoader.item.setProperty("mute", false)
                                osdToast.trigger("volume", Math.round(next) + "%")

                                wheel.accepted = true
                            }
                        }

                        // ===== Timecode HUD ====================================
                        //
                        // Shows when the user enabled it and any of:
                        //   - fullscreen with the chrome hidden (the original
                        //     always-on case),
                        //   - the Player settings card is open,
                        //   - the pointer is over the top or bottom player bar
                        //     (in windowed mode too).
                        //
                        // Two rounded pills, matching the OSD's look. `enabled:
                        // false` guarantees the viewport's click-to-pause and
                        // move-to-wake handlers keep working underneath; the
                        // format is chosen from Player settings (right-click
                        // the video), not by clicking the pill (a mouse move
                        // would hide the HUD first).
                        Item {
                            id: timecodeOverlay
                            anchors.fill: parent
                            z: 11
                            enabled: false
                            visible: opacity > 0.0
                            opacity: (modal.stage === "play"
                                      && modal.fullscreenTimecode
                                      && ((modal.fullscreen && !modal.chromeVisible)
                                          || modal.settingsOpen
                                          || topBarHover.hovered
                                          || bottomControlsHover.hovered
                                          || windowHeaderHover.hovered)) ? 1.0 : 0.0
                            Behavior on opacity {
                                NumberAnimation {
                                    duration: Theme.animationsEnabled ? 200 : 0
                                }
                            }

                            // Drop below the fullscreen top bar while it is
                            // up, so hover-to-show never paints the HUD on top
                            // of the title.
                            property real topGap: topBar.visible ? 74 : 20
                            Behavior on topGap {
                                NumberAnimation {
                                    duration: Theme.animationsEnabled ? 200 : 0
                                }
                            }

                            // Top-left: the pair chosen in Player settings.
                            Rectangle {
                                anchors.left: parent.left
                                anchors.top: parent.top
                                anchors.leftMargin: 20
                                anchors.topMargin: timecodeOverlay.topGap
                                radius: height / 2
                                color: "#99000000"
                                implicitWidth: elapsedTotalText.implicitWidth + 24
                                implicitHeight: 34

                                Text {
                                    id: elapsedTotalText
                                    anchors.centerIn: parent
                                    // `position` and `duration` are properties
                                    // of MpvObject, so the binding updates
                                    // automatically as they tick.
                                    text: modal.timecodeText()
                                    color: Theme.onArtwork
                                    font.pixelSize: 12
                                    font.family: "monospace"
                                    font.bold: true
                                }
                            }

                            // Top-right: wall clock in the system's own time
                            // format (12h/24h, AM/PM, whatever the OS picked).
                            Rectangle {
                                anchors.right: parent.right
                                anchors.top: parent.top
                                anchors.rightMargin: 20
                                anchors.topMargin: timecodeOverlay.topGap
                                radius: height / 2
                                color: "#99000000"
                                implicitWidth: currentTimeText.implicitWidth + 24
                                implicitHeight: 34

                                Text {
                                    id: currentTimeText
                                    anchors.centerIn: parent
                                    // `Qt.formatTime` needs an explicit
                                    // pattern, so ask the system locale for
                                    // its own short time format: 12h/24h and
                                    // AM/PM follow whatever the OS picked.
                                    text: Qt.formatTime(modal.clockNow,
                                        Qt.locale().timeFormat(Locale.ShortFormat))
                                    color: Theme.accent
                                    font.pixelSize: 14
                                    font.family: "monospace"
                                    font.bold: true
                                }
                            }

                            // One tick a second: enough for a locale format
                            // without seconds, and the minute boundary stays
                            // honest. Stops with the HUD.
                            Timer {
                                interval: 1000
                                repeat: true
                                running: timecodeOverlay.opacity > 0.0
                                triggeredOnStart: true
                                onTriggered: modal.clockNow = new Date()
                            }
                        }

                        Item {
                            id: topBar
                            anchors.top: parent.top
                            anchors.left: parent.left
                            anchors.right: parent.right
                            anchors.margins: 10
                            height: 50
                            z: 10
                            visible: opacity > 0.0
                            opacity: (modal.stage === "play" && modal.chromeVisible) ? 1.0 : 0.0

                            Behavior on opacity { NumberAnimation { duration: 200 } }

                            // Darkest at the top edge, clear further down.
                            Rectangle {
                                anchors.fill: parent
                                anchors.margins: -10
                                anchors.bottomMargin: -60
                                gradient: Gradient {
                                    GradientStop { position: 0.0; color: "#e6000000" }
                                    GradientStop { position: 0.3; color: "#b3000000" }
                                    GradientStop { position: 0.6; color: "#66000000" }
                                    GradientStop { position: 1.0; color: "transparent" }
                                }
                            }

                            // The bar owns the pointer: clicks and the wheel
                            // must not fall through to the video's
                            // click-to-pause / wheel-volume handlers.
                            MouseArea {
                                anchors.fill: parent
                                acceptedButtons: Qt.AllButtons
                                onWheel: function (wheel) { wheel.accepted = true }
                            }

                            HoverHandler {
                                id: topBarHover
                            }

                            RowLayout {
                                anchors.fill: parent
                                anchors.leftMargin: 8
                                anchors.rightMargin: 8
                                spacing: 8

                                TopButton {
                                    label: "\u2190"
                                    onClicked: modal.episodeLoading
                                        ? modal.leaveLoading() : modal.backToReleases()
                                }

                                ColumnLayout {
                                    Layout.fillWidth: true
                                    spacing: 0
                                    Text {
                                        Layout.fillWidth: true
                                        text: modal.animeTitle || modal.releaseTitle
                                        color: Theme.onArtwork
                                        font.pixelSize: 13
                                        font.bold: true
                                        elide: Text.ElideRight
                                    }
                                    Text {
                                        Layout.fillWidth: true
                                        text: modal.topSubtitle()
                                        color: Theme.onArtworkMuted
                                        font.pixelSize: 11
                                        elide: Text.ElideRight
                                    }
                                }

                                TopButton {
                                    label: modal.streamPillText()
                                    dot: modal.streamPillColor()
                                    showDot: !modal.localPlayback
                                    onClicked: modal.infoOpen = !modal.infoOpen
                                }
                                TopButton {
                                    label: modal.episodeNumber > 0
                                        ? "Episodes" : "Files (" + modal.files.length + ")"
                                    visible: modal.episodeNumber > 0 || modal.files.length > 1
                                    onClicked: modal.toggleDrawer()
                                }
                                TopButton {
                                    label: "\u2715"
                                    onClicked: modal.fullscreen
                                        ? modal.toggleFullscreen() : modal.close()
                                }
                            }
                        }

                        PlayerControls {
                            id: bottomControls
                            flat: true
                            anchors.bottom: parent.bottom
                            anchors.left: parent.left
                            anchors.right: parent.right
                            anchors.margins: 14
                            z: 10
                            visible: opacity > 0.0
                            opacity: (modal.stage === "play"
                                && !bottomControls.castViewActive
                                && (modal.chromeVisible || modal.seekOnlyVisible)) ? 1.0 : 0.0
                            timelineOnly: modal.peekLatched && !modal.chromeVisible
                            onVisibleChanged: if (!visible) modal.peekLatched = false

                            Behavior on opacity { NumberAnimation { duration: 200 } }

                            HoverHandler {
                                id: bottomControlsHover
                            }

                            player: playerLoader.item
                            loading: modal.episodeLoading
                            backend: modal.backend
                            playingUrl: modal.playingUrl
                            torrentId: modal.localPlayback ? -1 : modal.torrentId
                            // The live transfer chips (cache / speed / peers)
                            // read this. Null for local files: a downloaded
                            // file has no swarm, so those chips would be
                            // noise.
                            torrentStats: modal.localPlayback ? null : modal.progress
                            fileIdx: modal.chosenIdx
                            files: modal.files
                            fullscreen: modal.fullscreen
                            onOpenSettings: {
                                quickPanel.kind = ""
                                modal.settingsOpen = !modal.settingsOpen
                            }
                            // "Subs & audio" and the speed button have
                            // their own small panels above the bar.
                            onOpenSettingsTab: (tab) => {
                                const kind = tab === "subtitles" ? "tracks" : "speed"
                                const same = quickPanel.kind === kind
                                    || (kind === "tracks" && quickPanel.isDelay)
                                modal.settingsOpen = false
                                quickPanel.kind = same ? "" : kind
                            }
                            onToggleFullscreen: modal.toggleFullscreen()
                            onTriggerOSD: (icon, label) => osdToast.trigger(icon, label)
                            onSkipIntro: modal.doSkipIntro()
                            onSkipEnding: modal.doSkipEnding()
                            hasNextEpisode: modal.hasNextEpisode && !modal.episodeLoading
                            nextEpisodeLabel: modal.nextEpisodeLabel
                            onNextEpisode: if (!modal.episodeLoading) modal.advanceEpisode(1)
                        }

                        NextEpisodeCard {
                            id: nextEpisodeCard
                            visible: modal.nextPromptActive()
                            episodeNumber: modal.nextEpisodeNumber()
                            episodeTitle: modal.nextEpisodeTitle()
                            thumbnail: modal.nextEpisodeThumbnail()
                            progress: modal.nextPromptProgress()
                            remainingSeconds: modal.nextPromptRemaining()
                            autoNext: modal.autoPlayNext
                            fullscreen: modal.fullscreen
                            controlsVisible: bottomControls.opacity > 0.01
                            controlsHeight: bottomControls.height
                            onContinueRequested: modal.continueToNextEpisode()
                            onCancelRequested: modal.cancelNextEpisodePrompt()
                        }

                        Rectangle {
                            id: infoCard
                            visible: modal.infoOpen
                            anchors.top: parent.top
                            anchors.right: parent.right
                            anchors.margins: 14
                            anchors.topMargin: 70
                            z: 15
                            radius: 12
                            color: Theme.playerPanel
                            width: Math.min(390, Math.max(180,
                                (parent ? parent.width : 390) - 28))
                            readonly property real maxHeight: parent
                                ? Math.max(180, parent.height - 70 - 24) : 420
                            implicitHeight: Math.min(maxHeight, infoCol.implicitHeight + 24)
                            height: implicitHeight
                            onVisibleChanged: {
                                if (visible) {
                                    infoScroll.contentY = 0
                                    modal.refreshInfoDetails()
                                }
                            }

                            // Swallow wheel over the card padding/header so it
                            // never falls through to the video volume handler.
                            MouseArea {
                                anchors.fill: parent
                                acceptedButtons: Qt.NoButton
                                onWheel: function (wheel) { wheel.accepted = true }
                            }

                            ColumnLayout {
                                id: infoCol
                                anchors.left: parent.left
                                anchors.right: parent.right
                                anchors.top: parent.top
                                anchors.margins: 12
                                spacing: 6

                                RowLayout {
                                    id: infoHeader
                                    Layout.fillWidth: true
                                    spacing: 8
                                    Text {
                                        Layout.fillWidth: true
                                        text: "Media details"
                                        color: Theme.onArtwork
                                        font.pixelSize: 12
                                        font.bold: true
                                    }
                                    Text {
                                        text: "\u2715"
                                        color: infoCloseMouse.containsMouse ? Theme.accent : Theme.onArtworkMuted
                                        font.pixelSize: 13
                                        MouseArea {
                                            id: infoCloseMouse
                                            anchors.fill: parent
                                            hoverEnabled: true
                                            cursorShape: Qt.PointingHandCursor
                                            onClicked: modal.infoOpen = false
                                        }
                                    }
                                }

                                Flickable {
                                    id: infoScroll
                                    Layout.fillWidth: true
                                    Layout.preferredHeight: Math.min(infoBody.implicitHeight,
                                        Math.max(60, infoCard.maxHeight - 24
                                            - infoHeader.implicitHeight - 6))
                                    contentWidth: width
                                    contentHeight: infoBody.implicitHeight
                                    clip: true
                                    boundsBehavior: Flickable.DragAndOvershootBounds
                                    flickableDirection: Flickable.VerticalFlick

                                    // Always consume wheel events so they never fall
                                    // through to the player's volume handler.
                                    WheelHandler {
                                        acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
                                        blocking: true
                                        onWheel: function (wheel) {
                                            modal.scrollWithOverscroll(infoScroll, wheel)
                                        }
                                    }

                                    ColumnLayout {
                                        id: infoBody
                                        width: infoScroll.width
                                        spacing: 3

                                        Repeater {
                                            model: infoModel
                                            delegate: ColumnLayout {
                                                id: infoEntry
                                                required property string entryKind
                                                required property string entryTitle
                                                required property string entryKey
                                                required property string entryValue
                                                required property bool entryTop
                                                Layout.fillWidth: true
                                                Layout.topMargin: entryTop ? 9 : 0
                                                spacing: 3

                                                Text {
                                                    visible: infoEntry.entryKind === "header"
                                                    text: infoEntry.entryTitle
                                                    color: Theme.accent
                                                    font.pixelSize: 10
                                                    font.bold: true
                                                    font.letterSpacing: 0.4
                                                }

                                                RowLayout {
                                                    visible: infoEntry.entryKind === "row"
                                                    Layout.fillWidth: true
                                                    spacing: 8

                                                    Text {
                                                        text: infoEntry.entryKey
                                                        color: Theme.onArtworkFaint
                                                        font.pixelSize: 11
                                                        Layout.preferredWidth: 112
                                                        Layout.alignment: Qt.AlignTop
                                                    }
                                                    Text {
                                                        text: infoEntry.entryValue
                                                        color: Theme.onArtwork
                                                        font.pixelSize: 11
                                                        font.family: "monospace"
                                                        wrapMode: Text.Wrap
                                                        Layout.fillWidth: true
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }

                        Rectangle {
                            id: resumePrompt
                            visible: modal.resumePromptOpen && modal.pendingResume !== null
                            anchors.horizontalCenter: parent.horizontalCenter
                            anchors.bottom: parent.bottom
                            anchors.bottomMargin: bottomControls.height + 22
                            z: 25
                            radius: height / 2
                            color: Theme.playerPanel
                            implicitWidth: resumeRow.implicitWidth + 36
                            implicitHeight: 52

                            RowLayout {
                                id: resumeRow
                                anchors.centerIn: parent
                                spacing: 12

                                Text {
                                    text: "Continue from "
                                        + modal.fmtTime(modal.pendingResume ? modal.pendingResume.positionSeconds : 0)
                                        + "?"
                                    color: Theme.onArtwork
                                    font.pixelSize: 12
                                    font.bold: true
                                }

                                Rectangle {
                                    height: 30
                                    radius: height / 2
                                    color: contMouse.containsMouse ? Theme.accentHover : Theme.accent
                                    implicitWidth: contLabel.implicitWidth + 20
                                    Text {
                                        id: contLabel
                                        anchors.centerIn: parent
                                        text: "Continue"
                                        color: "white"
                                        font.pixelSize: 11
                                        font.bold: true
                                    }
                                    MouseArea {
                                        id: contMouse
                                        anchors.fill: parent
                                        hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: {
                                            modal.resumeSeekTarget =
                                                modal.pendingResume ? modal.resumeTarget(modal.pendingResume) : -1
                                            modal.resumePromptOpen = false
                                        }
                                    }
                                }

                                Rectangle {
                                    height: 30
                                    radius: height / 2
                                    color: startMouse.containsMouse ? Theme.playerHover : Theme.playerFill
                                    implicitWidth: startLabel.implicitWidth + 20
                                    Text {
                                        id: startLabel
                                        anchors.centerIn: parent
                                        text: "Dismiss"
                                        color: Theme.onArtwork
                                        font.pixelSize: 11
                                        font.bold: true
                                    }
                                    MouseArea {
                                        id: startMouse
                                        anchors.fill: parent
                                        hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: {
                                            modal.resumePromptOpen = false
                                            modal.pendingResume = null
                                        }
                                    }
                                }
                            }
                        }

                        Rectangle {
                            id: skipOverlay
                            anchors.bottom: parent.bottom
                            anchors.right: parent.right
                            anchors.bottomMargin: bottomControls.height + 24
                            anchors.rightMargin: 24
                            z: 12
                            radius: height / 2
                            color: skipMouse.containsMouse ? "#f22a2a30" : Theme.playerPanel
                            implicitWidth: skipOverlayRow.implicitWidth + 32
                            implicitHeight: 40
                            
                            readonly property real pos: playerLoader.item ? (playerLoader.item.position || 0) : 0
                            readonly property real dur: playerLoader.item ? (playerLoader.item.duration || 0) : 0
                            
                            readonly property string chap: {
                                if (!playerLoader.item) return ""
                                const chapters = playerLoader.item.chapterList
                                if (chapters && chapters.length > 0) {
                                    for (var i = chapters.length - 1; i >= 0; i--) {
                                        const ch = chapters[i]
                                        if (ch && ch.time !== undefined && ch.time <= pos) {
                                            return ch.title || ""
                                        }
                                    }
                                }
                                return ""
                            }
                            
                            readonly property bool isOpTime: modal.openingChapterPattern.test(chap)
                            readonly property bool isEdTime: modal.endingChapterPattern.test(chap)
                            
                            visible: modal.stage === "play" && !modal.episodeLoading
                                && !modal.nextPromptActive()
                                && modal.chromeVisible && !quickPanel.visible
                                && (isOpTime || isEdTime)

                            RowLayout {
                                id: skipOverlayRow
                                anchors.centerIn: parent
                                spacing: 8

                                PlayerIcon {
                                    kind: "forward"
                                    color: Theme.accent
                                    width: 14; height: 14
                                }

                                Text {
                                    text: skipOverlay.isEdTime ? "SKIP ENDING [S]" : "SKIP OPENING [S]"
                                    color: Theme.onArtwork
                                    font.pixelSize: 11
                                    font.bold: true
                                    font.letterSpacing: 0.8
                                }
                            }

                            MouseArea {
                                id: skipMouse
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: modal.doSkipSection()
                            }
                        }

                        Rectangle {
                            id: osdToast
                            anchors.centerIn: parent
                            z: 20
                            height: 64
                            radius: height / 2
                            implicitWidth: Math.max(64, osdRow.implicitWidth + 32)
                            color: "#b3000000"
                            opacity: 0.0
                            scale: 0.85
                            visible: opacity > 0.0

                            property string iconKind: "play"
                            property string labelText: ""
                            property var lastPauseState: undefined

                            function trigger(kind, label) {
                                iconKind = kind
                                labelText = label || ""
                                osdAnim.restart()
                            }

                            RowLayout {
                                id: osdRow
                                anchors.centerIn: parent
                                spacing: 8

                                PlayerIcon {
                                    kind: osdToast.iconKind
                                    color: Theme.accent
                                    width: 24
                                    height: 24
                                }

                                Text {
                                    visible: osdToast.labelText.length > 0
                                    text: osdToast.labelText
                                    color: Theme.onArtwork
                                    font.pixelSize: 13
                                    font.bold: true
                                }
                            }

                            ParallelAnimation {
                                id: osdAnim
                                NumberAnimation { target: osdToast; property: "opacity"; from: 1.0; to: 0.0; duration: 650; easing.type: Easing.OutQuad }
                                NumberAnimation { target: osdToast; property: "scale"; from: 0.85; to: 1.15; duration: 650; easing.type: Easing.OutQuad }
                            }
                        }

                        Connections {
                            target: playerLoader.item
                            function onPausedChanged() {
                                if (!playerLoader.item || modal.stage !== "play") return
                                const currentPaused = playerLoader.item.paused
                                if (osdToast.lastPauseState === undefined) {
                                    osdToast.lastPauseState = currentPaused
                                    return
                                }
                                if (osdToast.lastPauseState !== currentPaused) {
                                    osdToast.lastPauseState = currentPaused
                                    osdToast.trigger(currentPaused ? "pause" : "play", "")
                                }
                            }
                        }

                        // Load the ClearLogo independently of the splash's
                        // visibility. Tracking image readiness on this always
                        // active item keeps the logo consistent across initial
                        // loads and later rebuffers.
                        Image {
                            id: clearLogoLoader
                            x: 0
                            y: 0
                            width: 1
                            height: 1
                            opacity: 0
                            source: (DisplayPreferences.clearLogos
                                && modal.clearLogoUrl !== "")
                                ? modal.clearLogoUrl : ""
                            asynchronous: true
                            cache: true
                            onStatusChanged: {
                                if (status === Image.Ready) {
                                    modal.clearLogoFailed = false
                                    modal.clearLogoReady = true
                                } else if (status === Image.Error) {
                                    modal.clearLogoReady = false
                                    modal.clearLogoFailed = true
                                } else {
                                    modal.clearLogoReady = false
                                    if (status === Image.Null || status === Image.Loading)
                                        modal.clearLogoFailed = false
                                }
                                modal.logoResolvedForSplash()
                            }
                        }

                        // A click on the picture closes the quick panel; the
                        // control bar below stays usable.
                        MouseArea {
                            anchors.fill: parent
                            anchors.bottomMargin: bottomControls.height + 14
                            z: 30
                            visible: quickPanel.visible
                            onClicked: quickPanel.kind = ""
                        }

                        QuickPanel {
                            id: quickPanel
                            anchors.right: parent.right
                            anchors.bottom: parent.bottom
                            anchors.rightMargin: 20
                            anchors.bottomMargin: bottomControls.height + 22
                            maxHeight: parent.height - bottomControls.height - 100
                            z: 31
                            player: playerLoader.item
                            onReleaseKeyboardRequested: modal.forceActiveFocus()

                            Connections {
                                target: modal
                                function onChosenIdxChanged() { quickPanel.kind = "" }
                                function onEpisodeLoadingChanged() { quickPanel.kind = "" }
                                function onSettingsOpenChanged() {
                                    if (modal.settingsOpen) quickPanel.kind = ""
                                }
                            }
                        }

                        // Stremio-style loading splash: the work's wide banner
                        // as a plain darkened backdrop (no blur) with the
                        // ClearLogo in the middle. The logo starts dark and a
                        // glowing, true-colour copy sweeps left to right as each
                        // loading stage succeeds, reaching full glow once mpv
                        // reports the file ready. Sits below player chrome
                        // (z 10) so fullscreen controls stay usable.
                        Item {
                            id: loadingSplash
                            anchors.fill: parent
                            z: 9
                            visible: modal.stage === "play" && modal.episodeLoading

                            Rectangle {
                                anchors.fill: parent
                                color: "#050507"
                            }

                            Image {
                                id: splashBackdrop
                                anchors.fill: parent
                                // The wide banner, falling back to the portrait
                                // cover only when no banner was provided.
                                source: modal.animeBanner || modal.episodeThumbnail
                                fillMode: Image.PreserveAspectCrop
                                asynchronous: true
                                mipmap: true
                                smooth: true
                                visible: status === Image.Ready
                            }

                            // Darken the banner only; deliberately no blur.
                            Rectangle {
                                anchors.fill: parent
                                color: Qt.rgba(0.015, 0.015, 0.025, 0.58)
                            }

                            Column {
                                anchors.centerIn: parent
                                width: Math.min(parent.width - 96, 560)
                                spacing: 14

                                // Two copies of the ClearLogo: a dim base and a
                                // true-colour, glowing copy revealed from the
                                // left up to `episodeLoadFill`.
                                Item {
                                    id: splashLogoBox
                                    anchors.horizontalCenter: parent.horizontalCenter
                                    readonly property real naturalW:
                                        clearLogoLoader.implicitWidth > 0
                                            ? clearLogoLoader.implicitWidth : 1
                                    readonly property real naturalH:
                                        clearLogoLoader.implicitHeight > 0
                                            ? clearLogoLoader.implicitHeight : 1
                                    readonly property real fitScale: Math.min(
                                        Math.min(480, parent.width) / naturalW,
                                        160 / naturalH)
                                    readonly property string logoSource:
                                        (DisplayPreferences.clearLogos
                                            && modal.clearLogoUrl !== "")
                                        ? modal.clearLogoUrl : ""
                                    width: naturalW * fitScale
                                    height: naturalH * fitScale
                                    visible: modal.clearLogoVisible

                                    Image {
                                        id: logoBase
                                        anchors.fill: parent
                                        source: splashLogoBox.logoSource
                                        fillMode: Image.PreserveAspectFit
                                        asynchronous: true
                                        cache: true
                                        opacity: 0.34
                                    }

                                    // Lit copy plus glow. Padded so the halo is
                                    // not cut off, and masked for a soft edge.
                                    Item {
                                        id: logoFillLayer
                                        readonly property real pad: 24
                                        x: -pad
                                        y: -pad
                                        width: splashLogoBox.width + 2 * pad
                                        height: splashLogoBox.height + 2 * pad
                                        visible: modal.episodeLoadFill > 0.001
                                        layer.enabled: true
                                        layer.effect: MultiEffect {
                                            autoPaddingEnabled: false
                                            maskEnabled: true
                                            maskSource: logoFillMask
                                            maskThresholdMin: 0.5
                                            maskSpreadAtMin: 1.0
                                        }

                                        Image {
                                            id: logoLitSource
                                            x: logoFillLayer.pad
                                            y: logoFillLayer.pad
                                            width: splashLogoBox.width
                                            height: splashLogoBox.height
                                            source: splashLogoBox.logoSource
                                            fillMode: Image.PreserveAspectFit
                                            asynchronous: true
                                            cache: true
                                            visible: false
                                        }

                                        MultiEffect {
                                            anchors.fill: logoLitSource
                                            source: logoLitSource
                                            // Warm halo without recolouring the
                                            // artwork itself.
                                            shadowEnabled: true
                                            shadowColor: "#fff3d4"
                                            shadowBlur: 0.7
                                            shadowOpacity: 0.75
                                            shadowHorizontalOffset: 0
                                            shadowVerticalOffset: 0
                                        }
                                    }

                                    SoftWipeMask {
                                        id: logoFillMask
                                        width: logoFillLayer.width
                                        height: logoFillLayer.height
                                        fill: modal.episodeLoadFill
                                    }
                                }

                                // Without a logo, the title fills the same way.
                                Item {
                                    id: splashTitleBox
                                    width: parent.width
                                    height: splashTitle.implicitHeight
                                    visible: !modal.clearLogoVisible

                                    Text {
                                        id: splashTitle
                                        width: parent.width
                                        horizontalAlignment: Text.AlignHCenter
                                        text: modal.animeTitle || modal.playerHeading
                                        color: Theme.onArtwork
                                        font.pixelSize: 34
                                        font.bold: true
                                        wrapMode: Text.WordWrap
                                        opacity: 0.34
                                    }

                                    // Sized to the painted text, so the sweep
                                    // does not spend time on empty margins.
                                    Item {
                                        id: titleFillLayer
                                        readonly property real pad: 24
                                        x: (splashTitleBox.width - splashTitle.contentWidth) / 2 - pad
                                        y: -pad
                                        width: splashTitle.contentWidth + 2 * pad
                                        height: splashTitleBox.height + 2 * pad
                                        visible: modal.episodeLoadFill > 0.001
                                        layer.enabled: true
                                        layer.effect: MultiEffect {
                                            autoPaddingEnabled: false
                                            maskEnabled: true
                                            maskSource: titleFillMask
                                            maskThresholdMin: 0.5
                                            maskSpreadAtMin: 1.0
                                        }

                                        Text {
                                            id: splashTitleLit
                                            x: -titleFillLayer.x
                                            y: titleFillLayer.pad
                                            width: splashTitle.width
                                            horizontalAlignment: splashTitle.horizontalAlignment
                                            text: splashTitle.text
                                            color: splashTitle.color
                                            font: splashTitle.font
                                            wrapMode: splashTitle.wrapMode
                                            visible: false
                                        }

                                        MultiEffect {
                                            anchors.fill: splashTitleLit
                                            source: splashTitleLit
                                            shadowEnabled: true
                                            shadowColor: "#fff3d4"
                                            shadowBlur: 0.7
                                            shadowOpacity: 0.75
                                            shadowHorizontalOffset: 0
                                            shadowVerticalOffset: 0
                                        }
                                    }

                                    SoftWipeMask {
                                        id: titleFillMask
                                        width: titleFillLayer.width
                                        height: titleFillLayer.height
                                        fill: modal.episodeLoadFill
                                    }
                                }

                                Text {
                                    anchors.horizontalCenter: parent.horizontalCenter
                                    width: parent.width
                                    horizontalAlignment: Text.AlignHCenter
                                    visible: text.length > 0
                                    text: {
                                        const parts = []
                                        if (modal.episodeNumber > 0)
                                            parts.push("Episode " + modal.episodeNumber)
                                        const title = modal.currentEpisodeTitle()
                                        if (title.length > 0) parts.push(title)
                                        return parts.join(" \u00b7 ")
                                    }
                                    color: Theme.onArtworkMuted
                                    font.pixelSize: 15
                                    font.bold: true
                                    elide: Text.ElideRight
                                }

                                Text {
                                    anchors.horizontalCenter: parent.horizontalCenter
                                    text: modal.loadingStatusText()
                                    color: Theme.onArtworkMuted
                                    font.pixelSize: 12

                                    SequentialAnimation on opacity {
                                        loops: Animation.Infinite
                                        running: loadingSplash.visible && Theme.animationsEnabled
                                        NumberAnimation { from: 1.0; to: 0.55; duration: 900 }
                                        NumberAnimation { from: 0.55; to: 1.0; duration: 900 }
                                    }
                                }
                            }

                            Rectangle {
                                anchors.left: parent.left
                                anchors.top: parent.top
                                anchors.leftMargin: 14
                                anchors.topMargin: 14
                                // The top bar has its own back button.
                                visible: !modal.chromeVisible
                                implicitWidth: splashBackText.implicitWidth + 24
                                implicitHeight: 30
                                radius: height / 2
                                color: splashBackMouse.containsMouse
                                    ? Theme.playerHover : Theme.playerFill
                                Text {
                                    id: splashBackText
                                    anchors.centerIn: parent
                                    text: modal.localPlayback
                                        ? "\u2190 Downloads" : "\u2190 Releases"
                                    color: Theme.onArtwork
                                    font.pixelSize: 11
                                    font.bold: true
                                }
                                MouseArea {
                                    id: splashBackMouse
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: modal.leaveLoading()
                                }
                            }

                            Rectangle {
                                anchors.horizontalCenter: parent.horizontalCenter
                                anchors.bottom: parent.bottom
                                anchors.bottomMargin: 20
                                visible: modal.loadingSlow && !modal.localPlayback
                                    && !modal.episodeLoadReady
                                implicitWidth: slowText.implicitWidth + 28
                                implicitHeight: 32
                                radius: height / 2
                                color: slowMouse.containsMouse
                                    ? Theme.playerHover : Theme.playerFill
                                Text {
                                    id: slowText
                                    anchors.centerIn: parent
                                    text: modal.slowHint + " Pick another"
                                    color: Theme.onArtwork
                                    font.pixelSize: 11
                                    font.bold: true
                                }
                                MouseArea {
                                    id: slowMouse
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: modal.leaveLoading()
                                }
                            }
                        }

                        // Rebuffer after playback has already started: only the
                        // work logo pulses (scales up and down) over a lightly
                        // dimmed video, with no cover splash or text.
                        Item {
                            id: bufferingOverlay
                            anchors.fill: parent
                            z: 9
                            visible: modal.stage === "play"
                                && !modal.episodeLoading && modal.playerBuffering()

                            Rectangle {
                                anchors.fill: parent
                                color: Qt.rgba(0, 0, 0, 0.3)
                            }

                            BusyRing {
                                id: bufferingRing
                                anchors.centerIn: parent
                                spinning: bufferingOverlay.visible
                            }

                            Text {
                                anchors.horizontalCenter: parent.horizontalCenter
                                anchors.top: bufferingRing.bottom
                                anchors.topMargin: 14
                                visible: !modal.localPlayback && modal.torrentId >= 0
                                    && modal.progress !== null
                                text: {
                                    const p = modal.progress
                                    if (!p) return ""
                                    const peers = p.peersLive || 0
                                    return "\u2193 " + (p.downloadMbps || 0).toFixed(1)
                                        + " MiB/s \u00b7 " + peers
                                        + (peers === 1 ? " peer" : " peers")
                                }
                                color: Theme.ink
                                font.pixelSize: 13
                                font.bold: true
                            }
                        }
                    }

                    RowLayout {
                        Layout.fillWidth: true
                        visible: !modal.fullscreen && modal.stage !== "play"
                        Layout.bottomMargin: 16
                        spacing: 16 
                        Text {
                            text: modal.localPlayback
                                ? "\u2190 Back to downloads"
                                : "\u2190 Back to releases"
                            color: backMouse.containsMouse ? Theme.accent : Theme.inkMuted
                            font.pixelSize: 11
                            MouseArea {
                                id: backMouse
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: modal.episodeLoading
                                    ? modal.leaveLoading()
                                    : modal.backToReleases()
                            }
                        }
                        Text {
                            Layout.fillWidth: true
                            Layout.leftMargin: 16
                            visible: modal.stage === "play"
                            text: "\u25B8  " + modal.chosenFileName()
                            color: Theme.inkMuted
                            font.pixelSize: 11
                            elide: Text.ElideRight
                        }
                        Item { Layout.fillWidth: true; visible: modal.stage !== "play" }
                        Text {
                            visible: modal.stage !== "play"
                            text: modal.localPlayback
                                ? modal.files.length
                                    + (modal.files.length === 1
                                        ? " downloaded file" : " downloaded files")
                                : modal.files.length
                                    + (modal.files.length === 1 ? " file" : " files")
                            color: Theme.inkFaint
                            font.pixelSize: 11
                        }

                        Rectangle {
                            visible: modal.stage === "play" && modal.files.length > 1
                            Layout.alignment: Qt.AlignVCenter
                            Layout.leftMargin: 16
                            Layout.rightMargin: 4
                            implicitWidth: browseRow.implicitWidth + 22
                            implicitHeight: 28
                            radius: 8
                            color: browseMouse.containsMouse ? Theme.accentHover : Theme.accent

                            Row {
                                id: browseRow
                                anchors.centerIn: parent
                                spacing: 6
                                Text {
                                    anchors.verticalCenter: parent.verticalCenter
                                    text: "Browse files (" + modal.files.length + ")"
                                    color: "white"
                                    font.pixelSize: 11
                                    font.bold: true
                                }
                            }
                            MouseArea {
                                id: browseMouse
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: {
                                    modal.drawerFilesOnly = true
                                    modal.filesDrawerOpen = true
                                }
                            }
                        }
                    }

                    // Shown while picking a file. During playback the list
                    // lives in the slide-over drawer, so the video keeps the
                    // space the tiny list used to take.
                    ListView {
                        Layout.fillWidth: true
                        Layout.fillHeight: true
                        Layout.preferredHeight: 220
                        visible: !modal.fullscreen && modal.stage !== "play"
                        clip: true
                        spacing: 6
                        model: modal.visibleFiles()

                        delegate: Rectangle {
                            required property var modelData
                            required property int index
                            readonly property bool chosen: modelData.idx === modal.chosenIdx

                            width: ListView.view.width
                            height: 44
                            radius: 8
                            color: chosen ? Theme.playerSelected
                                : (pickHover.hovered ? Theme.glassFillHover : Theme.glassFillSubtle)
                            HoverHandler { id: pickHover }

                            MouseArea {
                                anchors.fill: parent
                                cursorShape: Qt.PointingHandCursor
                                onClicked: modal.play(modelData.idx)
                            }

                            RowLayout {
                                anchors.fill: parent
                                anchors.leftMargin: 12
                                anchors.rightMargin: 10
                                spacing: 10

                                Text {
                                    text: "\u25B8"
                                    color: Theme.accent
                                    font.pixelSize: 12
                                }
                                ColumnLayout {
                                    Layout.fillWidth: true
                                    spacing: 1
                                    Text {
                                        Layout.fillWidth: true
                                        text: modal.fileDisplayLabel(modelData)
                                        color: Theme.ink
                                        font.pixelSize: 11
                                        elide: Text.ElideRight
                                    }
                                    Text {
                                        text: modal.fileSubtitle(modelData)
                                        color: Theme.inkFaint
                                        font.pixelSize: 10
                                        elide: Text.ElideRight
                                        Layout.fillWidth: true
                                    }
                                }
                                Rectangle {
                                    visible: chosen
                                    radius: 6
                                    color: Theme.accent
                                    implicitWidth: playingText.implicitWidth + 14
                                    implicitHeight: 22
                                    Text {
                                        id: playingText
                                        anchors.centerIn: parent
                                        text: modal.stage === "play" ? "Playing" : "Loading\u2026"
                                        color: "white"
                                        font.pixelSize: 10
                                        font.bold: true
                                    }
                                }
                            }
                        }
                    }
                }

                // --- Files drawer (slide-over) -------------------------------------
                Item {
                    id: drawerLayer
                    anchors.fill: parent
                    z: 60
                    clip: true
                    visible: modal.filesDrawerOpen || drawerPanel.x < drawerLayer.width
                    onVisibleChanged: {
                        fileSearch.focus = false
                        modal.forceActiveFocus()
                        if (!visible) fileSearch.clear()
                    }

                    Rectangle {
                        anchors.fill: parent
                        color: Qt.rgba(0, 0, 0, 0.25)
                        opacity: modal.filesDrawerOpen ? 1 : 0
                        Behavior on opacity {
                            NumberAnimation { duration: Theme.animationsEnabled ? 180 : 0 }
                        }
                        MouseArea {
                            anchors.fill: parent
                            onClicked: modal.filesDrawerOpen = false
                            // Consume wheel so scrolling the dimmed area never changes volume.
                            onWheel: function (wheel) { wheel.accepted = true }
                        }
                    }

                    Item {
                        id: drawerPanel
                        anchors.top: parent.top
                        anchors.bottom: parent.bottom
                        width: Math.min(400, drawerLayer.width - 40)
                        x: drawerLayer.width

                        states: State {
                            name: "open"
                            when: modal.filesDrawerOpen
                            PropertyChanges {
                                target: drawerPanel
                                x: drawerLayer.width - drawerPanel.width
                            }
                        }

                        // Only fires on an actual state change (open<->closed). The slide is
                        // animated; the closed-position resize is not.
                        transitions: Transition {
                            NumberAnimation {
                                properties: "x"
                                duration: Theme.animationsEnabled ? 240 : 0
                                easing.type: Easing.OutCubic
                            }
                        }

                        Rectangle {
                            anchors.fill: parent
                            // The fade reaches past the panel, so hide it once
                            // the panel has slid off screen.
                            visible: drawerPanel.x < drawerLayer.width - 1
                            anchors.leftMargin: -90
                            gradient: Gradient {
                                orientation: Gradient.Horizontal
                                GradientStop { position: 0.0; color: "#00000000" }
                                GradientStop { position: 0.12; color: "#b3000000" }
                                GradientStop { position: 0.26; color: "#f6050508" }
                                GradientStop { position: 1.0; color: "#fc050508" }
                            }
                        }

                        // Swallow clicks and wheel so they never reach the player behind.
                        MouseArea {
                            anchors.fill: parent
                            onWheel: function (wheel) { wheel.accepted = true }
                        }

                        ColumnLayout {
                            anchors.fill: parent
                            anchors.margins: 16
                            spacing: 8

                            RowLayout {
                                Layout.fillWidth: true
                                spacing: 8

                                Text {
                                    text: !modal.drawerShowsFiles ? "EPISODES"
                                        : (modal.localPlayback ? "DOWNLOADED FILES" : "RELEASE FILES")
                                    color: Theme.accent
                                    font.pixelSize: 11
                                    font.bold: true
                                    font.letterSpacing: 1.2
                                }
                                Text {
                                    Layout.fillWidth: true
                                    text: !modal.drawerShowsFiles ? ""
                                        : modal.files.length
                                            + (modal.files.length === 1 ? " file" : " files")
                                    color: Theme.onArtworkFaint
                                    font.pixelSize: 11
                                }
                                Rectangle {
                                    Layout.alignment: Qt.AlignVCenter
                                    Layout.preferredWidth: 30
                                    Layout.preferredHeight: 30
                                    radius: 15
                                    color: drawerCloseMouse.containsMouse ? Theme.playerHover : "transparent"
                                    PlayerIcon {
                                        anchors.centerIn: parent
                                        kind: "close"
                                        color: Theme.onArtworkMuted
                                        width: 11; height: 11
                                    }
                                    MouseArea {
                                        id: drawerCloseMouse
                                        anchors.fill: parent
                                        hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: modal.filesDrawerOpen = false
                                        onWheel: function (wheel) { wheel.accepted = true }
                                    }
                                }
                            }

                            // "Show files only" + search + switch on one row.
                            // - Episodes mode (switch off): label fills, search hidden, switch right.
                            // - Files mode with episode context: label | search (fills) | switch.
                            // - Direct file list (episodeNumber <= 0): search fills full width.
                            RowLayout {
                                Layout.fillWidth: true
                                spacing: 8

                                Text {
                                    visible: modal.episodeNumber > 0
                                    Layout.fillWidth: !modal.drawerShowsFiles
                                    Layout.alignment: Qt.AlignVCenter
                                    text: "Show files only"
                                    color: Theme.onArtworkMuted
                                    font.pixelSize: 11
                                    elide: Text.ElideRight
                                }

                                TextField {
                                    id: fileSearch
                                    visible: modal.drawerShowsFiles
                                    Layout.fillWidth: true
                                    Layout.preferredHeight: 28
                                    Layout.alignment: Qt.AlignVCenter
                                    leftPadding: 12
                                    rightPadding: 12
                                    topPadding: 0
                                    bottomPadding: 0
                                    verticalAlignment: TextInput.AlignVCenter
                                    focus: false
                                    placeholderText: "Search files\u2026"
                                    color: Theme.onArtwork
                                    placeholderTextColor: Theme.onArtworkFaint
                                    font.pixelSize: 11
                                    background: Rectangle {
                                        radius: height / 2
                                        color: Theme.playerFill
                                        border.width: fileSearch.activeFocus ? 1 : 0
                                        border.color: Theme.accent
                                    }
                                    onTextChanged: modal.fileFilter = text
                                    // Enter or Escape hands the keyboard back to the player.
                                    Keys.onReturnPressed: {
                                        fileSearch.focus = false
                                        modal.forceActiveFocus()
                                    }
                                    Keys.onEscapePressed: {
                                        fileSearch.focus = false
                                        modal.forceActiveFocus()
                                    }
                                }

                                ThemedSwitch {
                                    visible: modal.episodeNumber > 0
                                    Layout.alignment: Qt.AlignVCenter
                                    checked: modal.drawerFilesOnly
                                    onToggled: modal.drawerFilesOnly = checked
                                }
                            }

                            ListView {
                                id: episodeView
                                Layout.fillWidth: true
                                Layout.fillHeight: true
                                visible: !modal.drawerShowsFiles
                                clip: true
                                spacing: 4
                                boundsBehavior: Flickable.DragAndOvershootBounds
                                ScrollBar.vertical: ScrollBar {}
                                model: modal.episodeList()

                                // A pending auto-scroll flushes as soon as rows and geometry exist.
                                onCountChanged: modal.flushDrawerScroll()
                                onHeightChanged: modal.flushDrawerScroll()

                                // Wheel scrolling with overscroll, always accepted so
                                // nothing leaks to the video's volume handler underneath.
                                WheelHandler {
                                    acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
                                    blocking: true
                                    onWheel: function (wheel) {
                                        modal.scrollWithOverscroll(episodeView, wheel)
                                    }
                                }

                                delegate: Rectangle {
                                    id: episodeRow
                                    required property var modelData
                                    readonly property bool current:
                                        modelData.number === modal.episodeNumber
                                    readonly property var file:
                                        modal.fileForEpisode(modelData.number)
                                    width: ListView.view.width - 10
                                    height: 58
                                    radius: 8
                                    color: current ? Theme.playerSelected
                                        : (episodeMouse.containsMouse ? Theme.playerHover : "transparent")

                                    Rectangle {
                                        id: episodeArt
                                        x: 6
                                        anchors.verticalCenter: parent.verticalCenter
                                        width: 80
                                        height: 45
                                        radius: 5
                                        color: Theme.playerFill
                                        clip: true
                                        Image {
                                            anchors.fill: parent
                                            source: episodeRow.modelData.thumbnail
                                                || modal.episodeThumbnail
                                            sourceSize.width: 160
                                            fillMode: Image.PreserveAspectCrop
                                            asynchronous: true
                                        }
                                    }
                                    Column {
                                        anchors.left: episodeArt.right
                                        anchors.right: parent.right
                                        anchors.margins: 10
                                        anchors.verticalCenter: parent.verticalCenter
                                        spacing: 2
                                        Text {
                                            width: parent.width
                                            text: (episodeRow.modelData.title
                                                ? episodeRow.modelData.number + ". "
                                                    + episodeRow.modelData.title
                                                : "Episode " + episodeRow.modelData.number)
                                            color: Theme.onArtwork
                                            font.pixelSize: 12
                                            font.bold: true
                                            elide: Text.ElideRight
                                        }
                                        Text {
                                            width: parent.width
                                            text: episodeRow.file
                                                ? (episodeRow.file.name || "")
                                                : "No matching file"
                                            color: Theme.onArtworkFaint
                                            font.pixelSize: 10
                                            // The episode number and quality tags sit at
                                            // the end of a release name, so keep both ends.
                                            elide: Text.ElideMiddle
                                        }
                                        Text {
                                            visible: episodeRow.current
                                            text: "Playing"
                                            color: Theme.accent
                                            font.pixelSize: 10
                                        }
                                    }
                                    MouseArea {
                                        id: episodeMouse
                                        anchors.fill: parent
                                        hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: {
                                            modal.filesDrawerOpen = false
                                            modal.playEpisode(episodeRow.modelData.number)
                                        }
                                    }
                                }
                            }

                            ListView {
                                id: fileList
                                visible: modal.drawerShowsFiles
                                Layout.fillWidth: true
                                Layout.fillHeight: true
                                clip: true
                                spacing: 6
                                boundsBehavior: Flickable.DragAndOvershootBounds
                                model: modal.visibleFiles()
                                onCountChanged: modal.flushDrawerScroll()
                                onHeightChanged: modal.flushDrawerScroll()
                                ScrollBar.vertical: ScrollBar {}

                                // Same wheel takeover as episodeView.
                                WheelHandler {
                                    acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
                                    blocking: true
                                    onWheel: function (wheel) {
                                        modal.scrollWithOverscroll(fileList, wheel)
                                    }
                                }

                                delegate: Rectangle {
                                    required property var modelData
                                    readonly property bool chosen: modelData.idx === modal.chosenIdx

                                    width: ListView.view.width - 10
                                    height: 48
                                    radius: 8
                                    color: chosen ? Theme.playerSelected
                                        : (fileRowMouse.containsMouse ? Theme.playerHover : "transparent")

                                    MouseArea {
                                        id: fileRowMouse
                                        anchors.fill: parent
                                        hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: {
                                            modal.filesDrawerOpen = false
                                            if (!chosen) modal.play(modelData.idx)
                                        }
                                    }

                                    RowLayout {
                                        anchors.fill: parent
                                        anchors.leftMargin: 10
                                        anchors.rightMargin: 10
                                        spacing: 10

                                        Text {
                                            text: "\u25B8"
                                            color: Theme.accent
                                            font.pixelSize: 11
                                        }
                                        ColumnLayout {
                                            Layout.fillWidth: true
                                            spacing: 1
                                            Text {
                                                Layout.fillWidth: true
                                                text: modal.fileDisplayLabel(modelData)
                                                color: Theme.onArtwork
                                                font.pixelSize: 11
                                                elide: Text.ElideRight
                                            }
                                            Text {
                                                Layout.fillWidth: true
                                                text: modal.fileSubtitle(modelData)
                                                color: Theme.onArtworkFaint
                                                font.pixelSize: 10
                                                elide: Text.ElideRight
                                            }
                                        }
                                        Rectangle {
                                            visible: chosen
                                            radius: 6
                                            color: Theme.accent
                                            implicitWidth: drawerPlayingText.implicitWidth + 16
                                            implicitHeight: 20
                                            Text {
                                                id: drawerPlayingText
                                                anchors.centerIn: parent
                                                text: "Playing"
                                                color: "white"
                                                font.pixelSize: 10
                                                font.bold: true
                                            }
                                        }
                                    }
                                }

                                Text {
                                    anchors.centerIn: parent
                                    visible: fileList.count === 0
                                    text: "No files match."
                                    color: Theme.onArtworkFaint
                                    font.pixelSize: 12
                                }
                            }
                        }
                    }
                }
            }

            // --- Window Footer -----------------------------------
            Item {
                Layout.fillWidth: true
                Layout.preferredHeight: visible ? 48 : 0
                visible: !modal.fullscreen && modal.stage !== "play"

                Rectangle {
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.top: parent.top
                    height: 1
                    color: Theme.glassBorder
                }

                RowLayout {
                    anchors.fill: parent
                    anchors.leftMargin: 20
                    anchors.rightMargin: 20
                    spacing: 10

                    Text {
                        visible: modal.copied
                        text: "Magnet copied"
                        color: Theme.accent
                        font.pixelSize: 11
                    }

                    Rectangle {
                        Layout.alignment: Qt.AlignVCenter
                        implicitWidth: speedFooterRow.implicitWidth + 20
                        height: 26
                        radius: 8
                        color: speedFooterMouse.containsMouse
                            ? Theme.glassFillHover : Theme.glassFillSubtle
                        border.width: 1
                        border.color: SpeedTestStore.running
                            ? Theme.accent : Theme.glassBorder

                        Row {
                            id: speedFooterRow
                            anchors.centerIn: parent
                            spacing: 6

                            Text {
                                anchors.verticalCenter: parent.verticalCenter
                                text: {
                                    if (SpeedTestStore.running) {
                                        const pct = SpeedTestStore.progress
                                            ? SpeedTestStore.progress.percent : 0
                                        return "Testing\u2026 " + pct + "%"
                                    }
                                    if (SpeedTestStore.result !== null) {
                                        return "down " + SpeedTestStore.downloadText()
                                            + " \u00b7 " + SpeedTestStore.latencyText()
                                    }
                                    return "Test speed"
                                }
                                color: SpeedTestStore.result !== null
                                    ? Theme.accent : Theme.inkMuted
                                font.pixelSize: 11
                            }
                        }

                        MouseArea {
                            id: speedFooterMouse
                            anchors.fill: parent
                            hoverEnabled: true
                            enabled: !SpeedTestStore.running
                            cursorShape: SpeedTestStore.running
                                ? Qt.ArrowCursor : Qt.PointingHandCursor
                            onClicked: SpeedTestStore.run()
                        }
                    }

                    Item { Layout.fillWidth: true }

                    Text {
                        text: "Close"
                        color: footerClose.containsMouse ? Theme.accent : Theme.inkMuted
                        font.pixelSize: 12
                        MouseArea {
                            id: footerClose
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: modal.close()
                        }
                    }
                }
            }
        }

        MouseArea {
            anchors.fill: parent
            visible: modal.settingsOpen && modal.stage === "play"
            z: 99
            onClicked: modal.settingsOpen = false
            // The card is up; the video underneath must not take wheel
            // volume changes while the pointer wanders off the card.
            onWheel: function (wheel) { wheel.accepted = true }
        }

        PlayerSettings {
            id: settingsCard
            player: playerLoader.item
            subtitleStyle: modal.subtitleStyle
            shortcuts: modal.shortcutMap
            resumeBehavior: modal.resumeBehavior
            resumeRewind: modal.resumeRewind
            autoPlayNext: modal.autoPlayNext
            autoPickSimilarNextRelease: modal.autoPickSimilarNextRelease
            fullscreenTimecode: modal.fullscreenTimecode
            timecodeFormat: modal.timecodeFormat
            open: modal.settingsOpen
            visible: modal.settingsOpen && modal.stage === "play"
            z: 100
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            anchors.right: parent.right
            onCloseRequested: modal.settingsOpen = false
            onShortcutChanged: (action, sequence) => modal.setShortcut(action, sequence)
            onResumeChanged: (behavior, rewind) => modal.setResume(behavior, rewind)
            onAutoPlayNextToggled: (enabled) => modal.setAutoPlayNext(enabled)
            onAutoPickSimilarNextReleaseToggled: (enabled) => modal.setAutoPickSimilarNextRelease(enabled)
            onFullscreenTimecodeToggled: (enabled) => modal.setFullscreenTimecode(enabled)
            onTimecodeFormatSelected: (format) => modal.setTimecodeFormat(format)
            onSubtitleStyleEdited: (style, immediate) => modal.setSubtitleStyle(style, immediate)
        }
    }
}