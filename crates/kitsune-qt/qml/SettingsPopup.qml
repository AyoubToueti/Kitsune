// The reader's preferences, as a modal popup rather than a page. Mirrors the
// Svelte SettingsDrawer: account, player, appearance, playback & downloads.
//
// A popup (not a stack page) so opening it never disturbs the page beneath:
// the reader keeps their place and the grid stays loaded.
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import QtQuick.Dialogs

Popup {
    id: popup

    property var backend: null
    // The loaded settings object, edited in place and written back whole.
    property var current: null
    // Whether a token is stored, from `authStatus`.
    property bool signedIn: false

    signal releaseDetailsRequested()

    // True while `onSettingsReady` is populating the controls from disk.
    //
    // Every control auto-saves on change now, and that population step writes
    // to those same properties -- without this guard it would immediately
    // write the values straight back, and the resulting `settings_ready`
    // broadcast would start an endless save/read loop.
    property bool loading: false

    // Centred over the window.
    parent: Overlay.overlay
    anchors.centerIn: parent
    width: 700
    height: Math.min(760, (parent ? parent.height : 800) - 60)
    modal: true
    focus: true
    padding: 0
    closePolicy: Popup.CloseOnEscape | Popup.CloseOnPressOutside

    // Fetch fresh on every open, so a change made elsewhere is not clobbered.
    onOpened: {
        if (backend) {
            backend.getSettings()
            backend.authStatus()
            extensionsSection.refresh()
        }
    }

    // --- Dynamic Auto-Scroll to Speed Test Results ---
    property bool autoScrollOnResult: false

    NumberAnimation {
        id: smoothScrollAnim
        target: scrollArea
        property: "contentY"
        duration: 350
        easing.type: Easing.InOutQuad
    }

    function doScrollToBottom() {
        // Use callLater to wait for QML layout pass after result items become visible
        Qt.callLater(function() {
            if (!scrollArea) return
            const targetY = Math.max(0, scrollArea.contentHeight - scrollArea.height)
            smoothScrollAnim.stop()
            smoothScrollAnim.to = targetY
            smoothScrollAnim.start()
        })
    }

    Connections {
        target: SpeedTestStore

        function onRunningChanged() {
            if (SpeedTestStore.running) {
                popup.autoScrollOnResult = true
            } else if (popup.autoScrollOnResult) {
                popup.doScrollToBottom()
            }
        }

        function onResultChanged() {
            if (popup.autoScrollOnResult) {
                popup.doScrollToBottom()
            }
        }

        function onErrorChanged() {
            if (popup.autoScrollOnResult) {
                popup.doScrollToBottom()
            }
        }
    }

    Connections {
        target: popup.backend

        function onSettingsReady(json) {
            const s = JSON.parse(json)
            if (s === null) return
            popup.current = s
            // Suppress the auto-save handlers while the fields are being
            // filled in, or this population would write itself straight back.
            popup.loading = true
            // Text fields are only rewritten when they are not focused: a
            // save raised by another control would otherwise wipe whatever
            // the reader is halfway through typing here.
            if (!downloadField.activeFocus) downloadField.text = s.downloadDir || ""
            if (!libraryField.activeFocus) libraryField.text = s.libraryDir || ""
            if (!downloadLimitField.activeFocus) {
                downloadLimitField.text = (s.downloadLimitKbps !== undefined
                    && s.downloadLimitKbps !== null) ? String(s.downloadLimitKbps) : ""
            }
            if (!uploadLimitField.activeFocus) {
                uploadLimitField.text = (s.uploadLimitKbps !== undefined
                    && s.uploadLimitKbps !== null) ? String(s.uploadLimitKbps) : ""
            }
            concurrentBox.value = (s.maxConcurrentDownloads !== undefined
                && s.maxConcurrentDownloads > 0) ? s.maxConcurrentDownloads : 1
            seedersBox.value = s.minSeeders !== undefined ? s.minSeeders : 0
            popup.themeValue = s.theme || "system"
            popup.shortcuts = s.shortcuts || ({})
            popup.resumeValue = s.resumeBehavior || "ask"
            popup.rewindValue = (s.resumeRewindSeconds !== undefined && s.resumeRewindSeconds !== null)
                ? s.resumeRewindSeconds : 20
            popup.autoPlayNextValue = s.autoPlayNext !== false
            popup.autoPickSimilarNextValue = s.autoPickSimilarNextRelease !== false
            popup.binaryUnitsValue = s.useBinaryUnits === true
            popup.titleLanguageValue = s.titleLanguage || "english"
            popup.clearLogosValue = s.enableClearLogos !== false
            popup.autoCheckUpdatesValue = s.autoCheckUpdates !== false
            // Absent means "the default", which is RAM: an existing reader
            // must keep the behaviour they already have.
            popup.ramStreamingValue = s.ramStreaming !== false
            popup.ramBufferValue = (s.ramBufferMib >= 48) ? s.ramBufferMib : 256
            ramBufferBox.value = popup.ramBufferValue
            if (!castPortField.activeFocus) {
                castPortField.text = String(
                    s.castPort !== undefined && s.castPort >= 1024 ? s.castPort : 49200)
            }
            popup.loading = false
        }
        function onSettingsFailed(message) {
            popup.loading = false
            // Not a streaming outcome: a restart would not fix a bad payload.
            popup.restartOffered = false
            status.text = "Failed: " + message
        }
        function onAuthStatusReady(signedInNow) {
            popup.signedIn = signedInNow
        }
        function onAuthError(message) {
            // `authError` is a broadcast: every page listens for its own
            // account failures on it. A CLOSED settings popup must ignore
            // them, or a failure raised elsewhere prints in the footer of a
            // popup the reader is not looking at.
            if (!popup.opened) return
            popup.restartOffered = false
            status.text = message
        }
        function onStreamingModeApplied(applied, message) {
            // Also a broadcast-ish signal, but it only ever answers this
            // popup's own request, so the closed-popup guard is about the
            // note rather than the session.
            popup.streamingNote = message
            // Whatever the outcome, the footer is now talking about the
            // streaming mode -- so offer the restart beside that message. The
            // change always takes effect after a relaunch, applied live or
            // not.
            popup.restartOffered = true
            if (!popup.opened) return
            status.text = message
        }
        function onRestartFailed(message) {
            popup.restartOffered = false
            status.text = message
        }
    }

    // Which appearance segment is selected.
    property string themeValue: "system"

    // Which title form the UI shows: "english" or "romaji".
    property string titleLanguageValue: "english"

    // Whether the episode loading screen may show transparent anime title logos.
    property bool clearLogosValue: true

    // Resume behaviour: "ask" | "seek" | "fresh".
    property string resumeValue: "ask"
    // Seconds to rewind from the saved position on resume.
    property int rewindValue: 20
    // Whether the end-of-episode card advances to the next file on its own.
    property bool autoPlayNextValue: true
    // Whether Next Ep picks the release most like the one playing instead of
    // showing the normal next-episode release list.
    property bool autoPickSimilarNextValue: true

    // Whether the speed test reads in MiB/s rather than Mbps.
    property bool binaryUnitsValue: false

    // Whether Kitsune quietly checks GitHub at startup.
    property bool autoCheckUpdatesValue: true

    // Stream playback into RAM instead of writing pieces to disk.
    property bool ramStreamingValue: true
    // Size of that RAM buffer, in MiB.
    property int ramBufferValue: 256
    // Result of the last attempt to apply a mode change.
    property string streamingNote: ""
    // True while the footer carries a streaming-mode message, which is when
    // a restart button belongs beside it.
    property bool restartOffered: false

    // Player shortcut overrides, action -> key sequence. Edited by the
    // Shortcuts section and written back inside `current`.
    property var shortcuts: ({})

    // The actions the reader can rebind, with their built-in defaults. Kept in
    // sync with the `sc(...)` calls in EpisodeWatchModal.
    readonly property var shortcutActions: [
        { "key": "playPause",   "label": "Play / Pause",      "def": "Space" },
        { "key": "seekBack",    "label": "Seek back 5s",       "def": "Left" },
        { "key": "seekForward", "label": "Seek forward 5s",    "def": "Right" },
        { "key": "volumeUp",    "label": "Volume up",          "def": "Up" },
        { "key": "volumeDown",  "label": "Volume down",        "def": "Down" },
        { "key": "mute",        "label": "Mute",               "def": "M" },
        { "key": "fullscreen",  "label": "Toggle fullscreen",  "def": "F" },
        { "key": "skip",        "label": "Skip OP / ED",       "def": "S" }
    ]

    /// The current binding for an action, falling back to its default.
    function shortcutFor(key, def) {
        const v = popup.shortcuts[key]
        return (v && v.length > 0) ? v : def
    }

    /// Turn a key event into a Qt `Shortcut` sequence string, e.g. "Ctrl+Left".
    /// Mirrors the spellings QML accepts, so the saved value feeds straight
    /// back into a `Shortcut.sequence`.
    function sequenceFromEvent(event) {
        let mods = ""
        if (event.modifiers & Qt.ControlModifier) mods += "Ctrl+"
        if (event.modifiers & Qt.AltModifier) mods += "Alt+"
        if (event.modifiers & Qt.ShiftModifier) mods += "Shift+"
        if (event.modifiers & Qt.MetaModifier) mods += "Meta+"

        const text = event.text
        if (text && text.length > 0 && text.charCodeAt(0) >= 32
                && !(event.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier))) {
            return mods + text.toUpperCase()
        }
        const key = event.key
        const named = {
            32: "Space", 16777234: "Left", 16777236: "Right",
            16777235: "Up", 16777237: "Down", 16777220: "Return",
            16777217: "Tab", 16777216: "Escape", 16777219: "Backspace",
            16777223: "Delete"
        }
        if (named[key]) return mods + named[key]
        if (key >= 16777264 && key <= 16777299) return mods + "F" + (key - 16777263)
        if (text && text.length > 0) return mods + text.toUpperCase()
        return ""
    }

    function signIn() {
        if (!backend) return
        const url = backend.beginLogin()
        if (url && url.length > 0) Qt.openUrlExternally(url)
    }

    function disconnect() {
        if (backend) backend.logout()
    }

    // Write every edited field back as one Settings object. Untouched fields
    // ride along in `current`, so nothing else is reset.
    //
    // Called on every change now that the Done button is gone. The `loading`
    // guard is what makes that safe: while `onSettingsReady` is filling the
    // controls in, the change handlers would otherwise fire and write the
    // values straight back.
    function save() {
        if (!current || loading) return
        const s = current
        // `player`, `playerArgs` and `askEveryTime` are deliberately left
        // untouched: the Qt player is embedded-only, so those settings have no
        // effect here. They ride along in `current` so the Tauri app's values
        // are not reset by a save made from this popup.
        s.downloadDir = downloadField.text.length > 0 ? downloadField.text : null
        s.libraryDir = libraryField.text.length > 0 ? libraryField.text : null
        // An empty field means unlimited, not zero: zero would be a dead
        // transfer, and the backend treats both the same way anyway.
        s.downloadLimitKbps = downloadLimitField.text.length > 0
            ? parseInt(downloadLimitField.text) : null
        s.uploadLimitKbps = uploadLimitField.text.length > 0
            ? parseInt(uploadLimitField.text) : null
        s.maxConcurrentDownloads = Math.max(1, Math.round(concurrentBox.value))
        s.minSeeders = Math.round(seedersBox.value)
        s.theme = popup.themeValue
        s.resumeRewindSeconds = popup.rewindValue
        s.autoPlayNext = popup.autoPlayNextValue
        s.autoPickSimilarNextRelease = popup.autoPickSimilarNextValue
        s.shortcuts = popup.shortcuts
        s.resumeBehavior = popup.resumeValue
        s.useBinaryUnits = popup.binaryUnitsValue
        s.titleLanguage = popup.titleLanguageValue
        s.enableClearLogos = popup.clearLogosValue
        s.autoCheckUpdates = popup.autoCheckUpdatesValue
        s.ramStreaming = popup.ramStreamingValue
        s.ramBufferMib = Math.round(ramBufferBox.value)
        const castPort = parseInt(castPortField.text)
        s.castPort = isNaN(castPort) ? 49200 : castPort
        backend.setSettings(JSON.stringify(s))
    }

    /// Save the mode change, then ask the backend to restart the session.
    ///
    /// Two steps because the mode is baked into a session when it starts:
    /// `setSettings` only writes the file, and `applyStreamingMode` decides
    /// whether the running session can be replaced.
    function saveAndApplyStreaming() {
        popup.save()
        if (backend) backend.applyStreamingMode()
    }

    CastHelpPopup {
        id: castHelpPopup
        backend: popup.backend
    }

    // Installing closes and reopens the app, so make that explicit before the
    // reader commits. The download is already verified by this point.
    Popup {
        id: installConfirm
        parent: Overlay.overlay
        anchors.centerIn: parent
        width: 400
        height: 190
        modal: true
        focus: true
        padding: 18
        closePolicy: Popup.CloseOnEscape

        background: Rectangle {
            radius: 14
            color: Theme.surfaceRaised
            border.width: 1
            border.color: Theme.borderSubtle
        }

        contentItem: ColumnLayout {
            spacing: 12

            Text {
                Layout.fillWidth: true
                text: "Install " + (UpdateStore.available ? UpdateStore.available.version : "update") + "?"
                color: Theme.ink
                font.pixelSize: 16
                font.bold: true
            }
            Text {
                Layout.fillWidth: true
                text: "Kitsune will close, install the verified update, and reopen. "
                    + "Anything playing in the app will stop."
                color: Theme.inkMuted
                font.pixelSize: 11
                wrapMode: Text.WordWrap
            }
            Item { Layout.fillHeight: true }
            RowLayout {
                Layout.fillWidth: true
                spacing: 8

                Item { Layout.fillWidth: true }

                Rectangle {
                    width: 90; height: 32; radius: 8
                    color: cancelInstallMouse.containsMouse ? Theme.surfaceHover : "transparent"
                    border.width: 1
                    border.color: Theme.borderSubtle
                    Text {
                        anchors.centerIn: parent
                        text: "Cancel"
                        color: Theme.ink
                        font.pixelSize: 12
                    }
                    MouseArea {
                        id: cancelInstallMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: installConfirm.close()
                    }
                }

                Rectangle {
                    width: 140; height: 32; radius: 8
                    color: confirmInstallMouse.containsMouse ? Theme.accentHover : Theme.accent
                    Text {
                        anchors.centerIn: parent
                        text: "Install & restart"
                        color: "white"
                        font.pixelSize: 12
                        font.bold: true
                    }
                    MouseArea {
                        id: confirmInstallMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: {
                            installConfirm.close()
                            UpdateStore.install()
                        }
                    }
                }
            }
        }
    }

    FolderDialog {
        id: folderPicker
        title: "Choose download directory"
        onAccepted: {
            let p = selectedFolder.toString()
            if (p.startsWith("file://")) p = p.slice(7)
            downloadField.text = decodeURIComponent(p)
            popup.save()
        }
    }

    FolderDialog {
        id: libraryPicker
        title: "Choose library directory"
        onAccepted: {
            let p = selectedFolder.toString()
            if (p.startsWith("file://")) p = p.slice(7)
            libraryField.text = decodeURIComponent(p)
            popup.save()
        }
    }

    background: Rectangle {
        radius: 16
        color: Theme.surfaceRaised
        border.width: 1
        border.color: Theme.borderSubtle
    }

    contentItem: ColumnLayout {
        spacing: 0

        // --- Header -----------------------------------------------------
        Item {
            Layout.fillWidth: true
            Layout.preferredHeight: 60

            Text {
                anchors.left: parent.left
                anchors.leftMargin: 24
                anchors.verticalCenter: parent.verticalCenter
                text: "Settings"
                color: Theme.ink
                font.pixelSize: 18
                font.bold: true
            }

            Rectangle {
                anchors.right: parent.right
                anchors.rightMargin: 20
                anchors.verticalCenter: parent.verticalCenter
                width: 32
                height: 32
                radius: 8
                color: closeMouse.containsMouse ? Theme.surfaceHover : "transparent"
                border.width: 1
                border.color: Theme.borderSubtle

                PlayerIcon {
                    anchors.centerIn: parent
                    kind: "close"
                    color: closeMouse.containsMouse ? Theme.ink : Theme.inkMuted
                    width: 12
                    height: 12
                }

                MouseArea {
                    id: closeMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: popup.close()
                }
            }
        }

        // --- Body -------------------------------------------------------
        Flickable {
            id: scrollArea
            Layout.fillWidth: true
            Layout.fillHeight: true
            contentWidth: width
            contentHeight: bodyColumn.implicitHeight + 16
            clip: true
            boundsBehavior: Flickable.StopAtBounds

            ScrollBar.vertical: ScrollBar {
                policy: ScrollBar.AsNeeded
            }

            // Dynamically readjust target as contentHeight expands after results render
            onContentHeightChanged: {
                if (popup.autoScrollOnResult) {
                    popup.doScrollToBottom()
                }
            }

            // User manual scroll/flick cancels auto-scrolling
            onMovementStarted: popup.autoScrollOnResult = false
            onFlickStarted: popup.autoScrollOnResult = false

            ColumnLayout {
                id: bodyColumn
                width: parent.width
                spacing: 16

                // ===== AniList account ==================================
                Rectangle {
                    Layout.fillWidth: true
                    Layout.leftMargin: 24
                    Layout.rightMargin: 24
                    implicitHeight: accountCol.implicitHeight + 28
                    radius: 10
                    color: "transparent"
                    border.width: 1
                    border.color: Theme.borderSubtle

                    ColumnLayout {
                        id: accountCol
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.top: parent.top
                        anchors.margins: 14
                        spacing: 10

                        Text {
                            text: "ANILIST ACCOUNT"
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            font.bold: true
                            font.letterSpacing: 1.2
                        }

                        RowLayout {
                            Layout.fillWidth: true

                            Text {
                                text: popup.signedIn
                                    ? "●  Connected to AniList"
                                    : "○  Not signed in"
                                color: popup.signedIn ? Theme.healthGreen : Theme.inkMuted
                                font.pixelSize: 13
                            }
                            Item { Layout.fillWidth: true }

                            Rectangle {
                                width: 100
                                height: 30
                                radius: 8
                                color: acctMouse.containsMouse ? Theme.surfaceHover : "transparent"
                                border.width: 1
                                border.color: acctMouse.containsMouse ? Theme.accent : Theme.borderSubtle

                                Text {
                                    anchors.centerIn: parent
                                    text: popup.signedIn ? "Disconnect" : "Sign in"
                                    color: acctMouse.containsMouse ? Theme.accent : Theme.ink
                                    font.pixelSize: 12
                                }
                                MouseArea {
                                    id: acctMouse
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: popup.signedIn ? popup.disconnect() : popup.signIn()
                                }
                            }
                        }
                    }
                }

                // ===== Updates =========================================
                Rectangle {
                    Layout.fillWidth: true
                    Layout.leftMargin: 24
                    Layout.rightMargin: 24
                    implicitHeight: updateCol.implicitHeight + 28
                    radius: 10
                    color: "transparent"
                    border.width: 1
                    border.color: Theme.borderSubtle

                    ColumnLayout {
                        id: updateCol
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.top: parent.top
                        anchors.margins: 14
                        spacing: 10

                        Text {
                            text: "UPDATES"
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            font.bold: true
                            font.letterSpacing: 1.2
                        }

                        RowLayout {
                            Layout.fillWidth: true

                            ColumnLayout {
                                Layout.fillWidth: true
                                spacing: 2

                                Text {
                                    text: "Kitsune " + (UpdateStore.currentVersion.length > 0
                                        ? UpdateStore.currentVersion : "…")
                                    color: Theme.ink
                                    font.pixelSize: 13
                                    font.bold: true
                                }
                                Text {
                                    text: "Downloads are SHA-256 verified before they can be installed."
                                    color: Theme.inkFaint
                                    font.pixelSize: 10
                                    wrapMode: Text.WordWrap
                                }
                            }

                            ThemedSwitch {
                                checked: popup.autoCheckUpdatesValue
                                onToggled: {
                                    popup.autoCheckUpdatesValue = checked
                                    popup.save()
                                }
                            }
                        }

                        Text {
                            Layout.fillWidth: true
                            text: "Check for updates automatically at startup (at most once a day)."
                            color: Theme.inkMuted
                            font.pixelSize: 10
                            wrapMode: Text.WordWrap
                        }

                        Text {
                            Layout.fillWidth: true
                            visible: UpdateStore.statusText().length > 0
                            text: UpdateStore.statusText()
                            color: UpdateStore.error.length > 0 ? Theme.danger : Theme.inkMuted
                            font.pixelSize: 11
                            wrapMode: Text.WordWrap
                        }

                        Item {
                            Layout.fillWidth: true
                            Layout.preferredHeight: 8
                            visible: UpdateStore.downloading

                            readonly property real fraction: UpdateStore.percent() / 100

                            Rectangle {
                                anchors.fill: parent
                                radius: 4
                                color: Theme.surface
                                border.width: 1
                                border.color: Theme.borderSubtle
                            }

                            Rectangle {
                                anchors.left: parent.left
                                anchors.top: parent.top
                                anchors.bottom: parent.bottom
                                width: Math.max(parent.height, parent.width * parent.fraction)
                                radius: 4
                                color: Theme.accent

                                Behavior on width { NumberAnimation { duration: 180 } }
                            }
                        }

                        Text {
                            Layout.fillWidth: true
                            visible: UpdateStore.downloading
                            text: UpdateStore.downloadedText()
                            color: Theme.inkFaint
                            font.pixelSize: 10
                        }

                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 8

                            // Check now
                            Rectangle {
                                width: 100
                                height: 30
                                radius: 8
                                color: checkUpdateMouse.containsMouse && !UpdateStore.checking
                                    ? Theme.surfaceHover : "transparent"
                                border.width: 1
                                border.color: checkUpdateMouse.containsMouse && !UpdateStore.checking
                                    ? Theme.accent : Theme.borderSubtle
                                opacity: UpdateStore.checking || UpdateStore.downloading ? 0.5 : 1

                                Text {
                                    anchors.centerIn: parent
                                    text: UpdateStore.checking ? "Checking…" : "Check now"
                                    color: Theme.ink
                                    font.pixelSize: 11
                                }
                                MouseArea {
                                    id: checkUpdateMouse
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    enabled: !UpdateStore.checking && !UpdateStore.downloading
                                    cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
                                    onClicked: UpdateStore.check()
                                }
                            }

                            // Download the matching artifact
                            Rectangle {
                                width: 130
                                height: 30
                                radius: 8
                                visible: UpdateStore.available !== null
                                    && UpdateStore.canSelfInstall()
                                    && !UpdateStore.downloaded
                                color: downloadUpdateMouse.containsMouse && !UpdateStore.downloading
                                    ? Theme.accentHover : Theme.accent
                                opacity: UpdateStore.downloading ? 0.5 : 1

                                Text {
                                    anchors.centerIn: parent
                                    text: UpdateStore.downloading ? "Downloading…" : "Download update"
                                    color: "white"
                                    font.pixelSize: 11
                                    font.bold: true
                                }
                                MouseArea {
                                    id: downloadUpdateMouse
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    enabled: !UpdateStore.downloading
                                    cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
                                    onClicked: UpdateStore.download()
                                }
                            }

                            // Install + restart, only after verification
                            Rectangle {
                                width: 140
                                height: 30
                                radius: 8
                                visible: UpdateStore.downloaded
                                color: installUpdateMouse.containsMouse
                                    ? Theme.accentHover : Theme.accent

                                Text {
                                    anchors.centerIn: parent
                                    text: "Install & restart"
                                    color: "white"
                                    font.pixelSize: 11
                                    font.bold: true
                                }
                                MouseArea {
                                    id: installUpdateMouse
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: installConfirm.open()
                                }
                            }

                            // Release page, also the only path for deb/rpm
                            Rectangle {
                                width: 130
                                height: 30
                                radius: 8
                                visible: UpdateStore.available !== null
                                color: releasePageMouse.containsMouse
                                    ? Theme.surfaceHover : "transparent"
                                border.width: 1
                                border.color: releasePageMouse.containsMouse
                                    ? Theme.accent : Theme.borderSubtle

                                Text {
                                    anchors.centerIn: parent
                                    text: "Release notes"
                                    color: Theme.ink
                                    font.pixelSize: 11
                                }
                                MouseArea {
                                    id: releasePageMouse
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: popup.releaseDetailsRequested()
                                }
                            }

                            Item { Layout.fillWidth: true }
                        }

                        Text {
                            Layout.fillWidth: true
                            visible: UpdateStore.available !== null
                                && UpdateStore.canSelfInstall()
                                && !UpdateStore.downloaded
                            text: "Kitsune will download the new build and ask before restarting."
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            wrapMode: Text.WordWrap
                        }

                        Text {
                            Layout.fillWidth: true
                            visible: UpdateStore.available !== null
                                && !UpdateStore.canSelfInstall()
                            text: "This installation is managed by your package manager. "
                                + "Install the new release from the release page."
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            wrapMode: Text.WordWrap
                        }
                    }
                }

                // ===== Appearance =======================================
                Rectangle {
                    Layout.fillWidth: true
                    Layout.leftMargin: 24
                    Layout.rightMargin: 24
                    implicitHeight: themeCol.implicitHeight + 28
                    radius: 10
                    color: "transparent"
                    border.width: 1
                    border.color: Theme.borderSubtle

                    ColumnLayout {
                        id: themeCol
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.top: parent.top
                        anchors.margins: 14
                        spacing: 10

                        Text {
                            text: "APPEARANCE"
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            font.bold: true
                            font.letterSpacing: 1.2
                        }

                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 8
                            Repeater {
                                model: [
                                    { "value": "system", "label": "System" },
                                    { "value": "light", "label": "Light" },
                                    { "value": "dark", "label": "Dark" }
                                ]
                                delegate: Rectangle {
                                    required property var modelData
                                    Layout.fillWidth: true
                                    height: 34
                                    radius: 8
                                    readonly property bool active: popup.themeValue === modelData.value
                                    color: themeMouse.containsMouse && !active
                                        ? Theme.surfaceHover : "transparent"
                                    border.width: 1
                                    border.color: active ? Theme.accent : Theme.borderSubtle

                                    Text {
                                        anchors.centerIn: parent
                                        text: modelData.label
                                        color: active ? Theme.accent : Theme.inkMuted
                                        font.pixelSize: 12
                                        font.bold: active
                                    }
                                    MouseArea {
                                        id: themeMouse
                                        anchors.fill: parent
                                        hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: {
                                            popup.themeValue = modelData.value
                                            // Painted at once from the
                                            // singleton, then persisted.
                                            Theme.choice = popup.themeValue
                                            popup.save()
                                        }
                                    }
                                }
                            }
                        }

                        // Title language. Same segmented shape as the theme
                        // row above rather than a new component: two choices
                        // and no state beyond the value.
                        Text {
                            Layout.topMargin: 4
                            text: "TITLE LANGUAGE"
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            font.bold: true
                            font.letterSpacing: 1.2
                        }

                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 8

                            Repeater {
                                model: [
                                    { "value": "english", "label": "English" },
                                    { "value": "romaji", "label": "Romaji" }
                                ]
                                delegate: Rectangle {
                                    required property var modelData
                                    Layout.fillWidth: true
                                    height: 34
                                    radius: 8
                                    readonly property bool active:
                                        popup.titleLanguageValue === modelData.value
                                    color: titleLangMouse.containsMouse && !active
                                        ? Theme.surfaceHover : "transparent"
                                    border.width: 1
                                    border.color: active ? Theme.accent : Theme.borderSubtle

                                    Text {
                                        anchors.centerIn: parent
                                        text: modelData.label
                                        color: active ? Theme.accent : Theme.inkMuted
                                        font.pixelSize: 12
                                        font.bold: active
                                    }
                                    MouseArea {
                                        id: titleLangMouse
                                        anchors.fill: parent
                                        hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: {
                                            popup.titleLanguageValue = modelData.value
                                            // Apply before the round-trip so
                                            // every open page repaints now.
                                            TitlePreference.language = popup.titleLanguageValue
                                            popup.save()
                                        }
                                    }
                                }
                            }
                        }

                        // Names the order actually in force, since the choice
                        // falls back to the other forms when a work has no
                        // title in the chosen language.
                        Text {
                            Layout.fillWidth: true
                            text: "Falls back to the other form when a work has no title in the chosen language."
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            wrapMode: Text.WordWrap
                        }

                        Rectangle {
                            Layout.fillWidth: true
                            height: 1
                            color: Theme.borderSubtle
                        }

                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 12
                            Text {
                                text: "Show anime title logos"
                                color: Theme.ink
                                font.pixelSize: 12
                                Layout.fillWidth: true
                            }
                            ThemedSwitch {
                                checked: popup.clearLogosValue
                                onToggled: {
                                    popup.clearLogosValue = checked
                                    // Apply before the save round-trip so any
                                    // open detail page updates immediately.
                                    DisplayPreferences.clearLogos = checked
                                    popup.save()
                                }
                            }
                        }
                        Text {
                            Layout.fillWidth: true
                            text: "Uses transparent title artwork while an episode loads, and falls back to the plain text title when not."
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            wrapMode: Text.WordWrap
                        }
                    }
                }

                // ===== Resume ==========================================
                Rectangle {
                    Layout.fillWidth: true
                    Layout.leftMargin: 24
                    Layout.rightMargin: 24
                    implicitHeight: resumeCol.implicitHeight + 28
                    radius: 10
                    color: "transparent"
                    border.width: 1
                    border.color: Theme.borderSubtle

                    ColumnLayout {
                        id: resumeCol
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.top: parent.top
                        anchors.margins: 14
                        spacing: 10

                        Text {
                            text: "CONTINUE WATCHING"
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            font.bold: true
                            font.letterSpacing: 1.2
                        }
                        Text {
                            text: "What to do when an episode has a saved position."
                            color: Theme.inkFaint
                            font.pixelSize: 10
                        }

                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 8
                            Repeater {
                                model: [
                                    { "value": "ask", "label": "Ask each time" },
                                    { "value": "seek", "label": "Seek automatically" },
                                    { "value": "fresh", "label": "Start fresh" }
                                ]
                                delegate: Rectangle {
                                    required property var modelData
                                    Layout.fillWidth: true
                                    height: 34
                                    radius: 8
                                    readonly property bool active: popup.resumeValue === modelData.value
                                    color: resumeMouse.containsMouse && !active
                                        ? Theme.surfaceHover : "transparent"
                                    border.width: 1
                                    border.color: active ? Theme.accent : Theme.borderSubtle

                                    Text {
                                        anchors.centerIn: parent
                                        text: modelData.label
                                        color: active ? Theme.accent : Theme.inkMuted
                                        font.pixelSize: 11
                                        font.bold: active
                                    }
                                    MouseArea {
                                        id: resumeMouse
                                        anchors.fill: parent
                                        hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: {
                                            popup.resumeValue = modelData.value
                                            popup.save()
                                        }
                                    }
                                }
                            }
                        }

                        RowLayout {
                            Layout.fillWidth: true
                            Layout.topMargin: 4
                            Text {
                                text: "Rewind before resuming"
                                color: Theme.ink
                                font.pixelSize: 12
                                Layout.fillWidth: true
                            }
                            TextField {
                                id: rewindField
                                Layout.preferredWidth: 70
                                text: String(popup.rewindValue)
                                color: Theme.ink
                                font.pixelSize: 12
                                horizontalAlignment: TextInput.AlignHCenter
                                validator: IntValidator { bottom: 0; top: 3600 }
                                background: Rectangle {
                                    radius: 8; color: Theme.surface; border.width: 1
                                    border.color: rewindField.activeFocus ? Theme.accent : Theme.borderSubtle
                                }
                                onEditingFinished: {
                                    const n = parseInt(text, 10)
                                    popup.rewindValue = isFinite(n) && n >= 0 ? n : 0
                                    text = String(popup.rewindValue)
                                    popup.save()
                                }
                            }
                            Text {
                                text: "seconds"
                                color: Theme.inkMuted
                                font.pixelSize: 11
                            }
                        }
                        Text {
                            text: "A saved position is rewound by this much so you get a run-up into the scene."
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            wrapMode: Text.WordWrap
                            Layout.fillWidth: true
                        }

                        Rectangle {
                            Layout.fillWidth: true
                            height: 1
                            color: Theme.borderSubtle
                        }

                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 12
                            Text {
                                text: "Auto-play next episode"
                                color: Theme.ink
                                font.pixelSize: 12
                                Layout.fillWidth: true
                            }
                            ThemedSwitch {
                                checked: popup.autoPlayNextValue
                                onToggled: {
                                    popup.autoPlayNextValue = checked
                                    popup.save()
                                }
                            }
                        }
                        Text {
                            text: "Shows the next-episode card near the end and moves on by itself when its countdown finishes. Turn off to keep the card for a manual Continue or Cancel."
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            wrapMode: Text.WordWrap
                            Layout.fillWidth: true
                        }

                        Rectangle {
                            Layout.fillWidth: true
                            height: 1
                            color: Theme.borderSubtle
                        }

                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 12
                            Text {
                                text: "Keep the same release for next episode"
                                color: Theme.ink
                                font.pixelSize: 12
                                Layout.fillWidth: true
                            }
                            ThemedSwitch {
                                checked: popup.autoPickSimilarNextValue
                                onToggled: {
                                    popup.autoPickSimilarNextValue = checked
                                    popup.save()
                                }
                            }
                        }
                        Text {
                            text: "Next Ep searches for the next episode in the background and picks the release that best matches the one playing (group, quality, audio, codecs and subtitles). Turn off to always show the release list. If no close match is found, the list is shown either way."
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            wrapMode: Text.WordWrap
                            Layout.fillWidth: true
                        }
                    }
                }

                // ===== Player shortcuts =================================
                Rectangle {
                    Layout.fillWidth: true
                    Layout.leftMargin: 24
                    Layout.rightMargin: 24
                    implicitHeight: scCol.implicitHeight + 28
                    radius: 10
                    color: "transparent"
                    border.width: 1
                    border.color: Theme.borderSubtle

                    ColumnLayout {
                        id: scCol
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.top: parent.top
                        anchors.margins: 14
                        spacing: 8

                        Text {
                            text: "PLAYER SHORTCUTS"
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            font.bold: true
                            font.letterSpacing: 1.2
                        }
                        Text {
                            text: "Click a field and press the key you want. Esc cancels."
                            color: Theme.inkFaint
                            font.pixelSize: 10
                        }

                        Repeater {
                            model: popup.shortcutActions
                            delegate: RowLayout {
                                required property var modelData
                                Layout.fillWidth: true
                                spacing: 8

                                Text {
                                    Layout.fillWidth: true
                                    text: modelData.label
                                    color: Theme.ink
                                    font.pixelSize: 12
                                }

                                TextField {
                                    id: scField
                                    Layout.preferredWidth: 120
                                    readOnly: true
                                    horizontalAlignment: TextInput.AlignHCenter
                                    color: activeFocus ? Theme.accent : Theme.ink
                                    text: activeFocus
                                        ? "Press a key…"
                                        : popup.shortcutFor(modelData.key, modelData.def)
                                    font.pixelSize: 12
                                    font.family: "monospace"
                                    background: Rectangle {
                                        radius: 8
                                        color: Theme.surface
                                        border.width: 1
                                        border.color: scField.activeFocus ? Theme.accent : Theme.borderSubtle
                                    }

                                    Keys.onPressed: (event) => {
                                        if (event.key === Qt.Key_Escape) {
                                            const next = Object.assign({}, popup.shortcuts)
                                            delete next[modelData.key]
                                            popup.shortcuts = next
                                            focus = false
                                            popup.save()
                                            event.accepted = true
                                            return
                                        }
                                        if (event.key === Qt.Key_Shift || event.key === Qt.Key_Control
                                                || event.key === Qt.Key_Alt || event.key === Qt.Key_Meta) {
                                            event.accepted = true
                                            return
                                        }
                                        const seq = popup.sequenceFromEvent(event)
                                        if (seq.length > 0) {
                                            const next = Object.assign({}, popup.shortcuts)
                                            next[modelData.key] = seq
                                            popup.shortcuts = next
                                        }
                                        focus = false
                                        popup.save()
                                        event.accepted = true
                                    }
                                }
                            }
                        }
                    }
                }

                // ===== Extensions =======================================
                ExtensionsSection {
                    id: extensionsSection
                    Layout.fillWidth: true
                    Layout.leftMargin: 24
                    Layout.rightMargin: 24
                    backend: popup.backend
                }

                // ===== Playback & downloads =============================
                Rectangle {
                    Layout.fillWidth: true
                    Layout.leftMargin: 24
                    Layout.rightMargin: 24
                    Layout.bottomMargin: 8
                    implicitHeight: playCol.implicitHeight + 28
                    radius: 10
                    color: "transparent"
                    border.width: 1
                    border.color: Theme.borderSubtle

                    ColumnLayout {
                        id: playCol
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.top: parent.top
                        anchors.margins: 14
                        spacing: 10

                        Text {
                            text: "PLAYBACK & DOWNLOADS"
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            font.bold: true
                            font.letterSpacing: 1.2
                        }

                        Text { text: "Download Directory"; color: Theme.ink; font.pixelSize: 12; font.bold: true }
                        Text {
                            Layout.fillWidth: true
                            text: "Torrent pieces are cached here so incomplete downloads can resume after a restart. Defaults to the app data directory."
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            wrapMode: Text.WordWrap
                        }
                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 8

                            TextField {
                                id: downloadField
                                Layout.fillWidth: true
                                color: Theme.ink
                                placeholderText: "App data / kitsune / downloads"
                                placeholderTextColor: Theme.inkFaint
                                font.pixelSize: 12
                                background: Rectangle {
                                    radius: 8; color: Theme.surface; border.width: 1
                                    border.color: downloadField.activeFocus ? Theme.accent : Theme.borderSubtle
                                }
                                onEditingFinished: popup.save()
                            }
                            Rectangle {
                                width: 80; height: 32; radius: 8
                                color: browseMouse.containsMouse ? Theme.surfaceHover : "transparent"
                                border.width: 1
                                border.color: browseMouse.containsMouse ? Theme.accent : Theme.borderSubtle
                                Text {
                                    anchors.centerIn: parent
                                    text: "Browse…"
                                    color: browseMouse.containsMouse ? Theme.accent : Theme.ink
                                    font.pixelSize: 12
                                }
                                MouseArea {
                                    id: browseMouse
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: folderPicker.open()
                                }
                            }
                            Rectangle {
                                width: 60; height: 32; radius: 8
                                color: resetMouse.containsMouse ? Theme.surfaceHover : "transparent"
                                border.width: 1
                                border.color: resetMouse.containsMouse ? Theme.accent : Theme.borderSubtle
                                Text {
                                    anchors.centerIn: parent
                                    text: "Reset"
                                    color: resetMouse.containsMouse ? Theme.accent : Theme.ink
                                    font.pixelSize: 12
                                }
                                MouseArea {
                                    id: resetMouse
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: downloadField.text = ""
                                }
                            }
                        }

                        // The PERMANENT library, distinct from the download
                        // directory above: that one is the torrent cache and is
                        // safe to empty, while this one is where the reader's
                        // saved episodes actually live.
                        Text { text: "Library Directory"; color: Theme.ink; font.pixelSize: 12; font.bold: true }
                        Text {
                            Layout.fillWidth: true
                            text: "Where downloaded episodes are saved. Defaults to ~/Videos/Kitsune."
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            wrapMode: Text.WordWrap
                        }
                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 8

                            TextField {
                                id: libraryField
                                Layout.fillWidth: true
                                color: Theme.ink
                                placeholderText: "(system videos directory)"
                                placeholderTextColor: Theme.inkFaint
                                font.pixelSize: 12
                                background: Rectangle {
                                    radius: 8; color: Theme.surface; border.width: 1
                                    border.color: libraryField.activeFocus ? Theme.accent : Theme.borderSubtle
                                }
                                onEditingFinished: popup.save()
                            }
                            Rectangle {
                                width: 80; height: 32; radius: 8
                                color: libraryBrowseMouse.containsMouse ? Theme.surfaceHover : "transparent"
                                border.width: 1
                                border.color: libraryBrowseMouse.containsMouse ? Theme.accent : Theme.borderSubtle
                                Text {
                                    anchors.centerIn: parent
                                    text: "Browse…"
                                    color: libraryBrowseMouse.containsMouse ? Theme.accent : Theme.ink
                                    font.pixelSize: 12
                                }
                                MouseArea {
                                    id: libraryBrowseMouse
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: libraryPicker.open()
                                }
                            }
                            Rectangle {
                                width: 60; height: 32; radius: 8
                                color: libraryResetMouse.containsMouse ? Theme.surfaceHover : "transparent"
                                border.width: 1
                                border.color: libraryResetMouse.containsMouse ? Theme.accent : Theme.borderSubtle
                                Text {
                                    anchors.centerIn: parent
                                    text: "Reset"
                                    color: libraryResetMouse.containsMouse ? Theme.accent : Theme.ink
                                    font.pixelSize: 12
                                }
                                MouseArea {
                                    id: libraryResetMouse
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: libraryField.text = ""
                                }
                            }
                        }

                        // --- Bandwidth ------------------------------------
                        Text {
                            Layout.topMargin: 8
                            text: "BANDWIDTH"
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            font.bold: true
                            font.letterSpacing: 1.2
                        }

                        Text {
                            Layout.fillWidth: true
                            text: "Caps apply when the torrent engine next starts. "
                                + "Until then, \"Downloads at once\" is the instant lever."
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            wrapMode: Text.WordWrap
                        }

                        Text { text: "Download limit (KiB/s)"; color: Theme.ink; font.pixelSize: 12; font.bold: true }
                        TextField {
                            id: downloadLimitField
                            Layout.fillWidth: true
                            color: Theme.ink
                            placeholderText: "Unlimited"
                            placeholderTextColor: Theme.inkFaint
                            font.pixelSize: 12
                            validator: IntValidator { bottom: 0; top: 10000000 }
                            background: Rectangle {
                                radius: 8; color: Theme.surface; border.width: 1
                                border.color: downloadLimitField.activeFocus ? Theme.accent : Theme.borderSubtle
                            }
                            onEditingFinished: popup.save()
                        }

                        Text { text: "Upload limit (KiB/s)"; color: Theme.ink; font.pixelSize: 12; font.bold: true }
                        TextField {
                            id: uploadLimitField
                            Layout.fillWidth: true
                            color: Theme.ink
                            placeholderText: "Unlimited"
                            placeholderTextColor: Theme.inkFaint
                            font.pixelSize: 12
                            validator: IntValidator { bottom: 0; top: 10000000 }
                            background: Rectangle {
                                radius: 8; color: Theme.surface; border.width: 1
                                border.color: uploadLimitField.activeFocus ? Theme.accent : Theme.borderSubtle
                            }
                            onEditingFinished: popup.save()
                        }

                        // The concurrency cap is the lever that works WITHOUT a
                        // restart, so it sits next to the byte caps rather than
                        // in a section of its own.
                        Text {
                            Layout.topMargin: 4
                            text: "Downloads at once"
                            color: Theme.ink
                            font.pixelSize: 12
                            font.bold: true
                        }
                        Text {
                            Layout.fillWidth: true
                            text: "1 keeps a whole queue from competing for the same pipe."
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            wrapMode: Text.WordWrap
                        }
                        ThemedSpinBox {
                            id: concurrentBox
                            from: 1
                            to: 10
                            onEdited: popup.save()
                        }

                        Text {
                            Layout.topMargin: 4
                            text: "Minimum Seeders"
                            color: Theme.ink
                            font.pixelSize: 12
                            font.bold: true
                        }
                        ThemedSpinBox {
                            id: seedersBox
                            from: 0
                            to: 1000
                            onEdited: popup.save()
                        }
                    }
                }

                // --- Streaming mode --------------------------------------
                Rectangle {
                    Layout.fillWidth: true
                    Layout.leftMargin: 24
                    Layout.rightMargin: 24
                    implicitHeight: streamCol.implicitHeight + 28
                    radius: 10
                    color: "transparent"
                    border.width: 1
                    border.color: Theme.borderSubtle

                    ColumnLayout {
                        id: streamCol
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.top: parent.top
                        anchors.margins: 14
                        spacing: 10

                        Text {
                            text: "STREAMING"
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            font.bold: true
                            font.letterSpacing: 1.2
                        }

                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 8

                            Text {
                                Layout.fillWidth: true
                                text: "Stream episodes into RAM (no disk writes)"
                                color: Theme.ink
                                font.pixelSize: 12
                            }

                            ThemedSwitch {
                                id: ramSwitch
                                checked: popup.ramStreamingValue
                                onToggled: {
                                    popup.ramStreamingValue = checked
                                    popup.saveAndApplyStreaming()
                                }
                            }
                        }

                        Text {
                            Layout.fillWidth: true
                            text: "On, pieces are held in memory and nothing is written to disk. "
                                + "Off is the classic mode: pieces download to the directory above "
                                + "and the player streams them from there."
                            color: Theme.inkMuted
                            font.pixelSize: 11
                            wrapMode: Text.WordWrap
                        }

                        Text {
                            Layout.fillWidth: true
                            text: "If the disk is too full for a classic play, it falls back to RAM "
                                + "automatically so the episode still starts."
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            wrapMode: Text.WordWrap
                        }

                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 8

                            Text {
                                Layout.fillWidth: true
                                text: "RAM buffer (MiB)"
                                color: popup.ramStreamingValue ? Theme.ink : Theme.inkFaint
                                font.pixelSize: 12
                                font.bold: true
                            }

                            ThemedSpinBox {
                                id: ramBufferBox
                                from: 48
                                to: 4096
                                // The buffer only exists in RAM mode, so
                                // editing its size there would be a no-op.
                                enabled: popup.ramStreamingValue
                                onEdited: popup.saveAndApplyStreaming()
                            }
                        }

                        Text {
                            Layout.fillWidth: true
                            text: "Shared by every stream at once; 48 MiB is the floor one piece needs."
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            wrapMode: Text.WordWrap
                        }

                    }
                }

                // --- Casting ---------------------------------------------
                Rectangle {
                    Layout.fillWidth: true
                    Layout.leftMargin: 24
                    Layout.rightMargin: 24
                    implicitHeight: castCol.implicitHeight + 28
                    radius: 10
                    color: "transparent"
                    border.width: 1
                    border.color: Theme.borderSubtle

                    ColumnLayout {
                        id: castCol
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.top: parent.top
                        anchors.margins: 14
                        spacing: 10

                        Text {
                            text: "CASTING"
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            font.bold: true
                            font.letterSpacing: 1.2
                        }

                        Text {
                            Layout.fillWidth: true
                            text: "Cast the current episode to a DLNA/UPnP renderer or Chromecast on your local network. "
                                + "The player's Cast menu lists devices and accepts a description URL "
                                + "or chromecast://host:8009 directly."
                            color: Theme.inkMuted
                            font.pixelSize: 11
                            wrapMode: Text.WordWrap
                        }

                        Text {
                            text: "Cast port"
                            color: Theme.ink
                            font.pixelSize: 12
                            font.bold: true
                        }
                        TextField {
                            id: castPortField
                            Layout.preferredWidth: 120
                            color: Theme.ink
                            placeholderText: "49200"
                            placeholderTextColor: Theme.inkFaint
                            font.pixelSize: 12
                            validator: IntValidator { bottom: 1024; top: 65535 }
                            background: Rectangle {
                                radius: 8; color: Theme.surface; border.width: 1
                                border.color: castPortField.activeFocus ? Theme.accent : Theme.borderSubtle
                            }
                            onEditingFinished: popup.save()
                        }
                        Text {
                            Layout.fillWidth: true
                            text: "Kitsune tries this port and the next nine, so a firewall rule keeps working across restarts. "
                                + "If they are all busy it falls back to a temporary port, shown in the Cast menu. "
                                + "Changes apply the next time a cast bridge starts."
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            wrapMode: Text.WordWrap
                        }
                        Text {
                            Layout.fillWidth: true
                            text: "Casting blocked or no devices found? Use Cast help for step-by-step "
                                + "firewall rules and a discovery test. No need to disable the firewall."
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            wrapMode: Text.WordWrap
                        }
                        Rectangle {
                            id: castHelpButton
                            Layout.preferredWidth: 170
                            Layout.preferredHeight: 34
                            radius: 8
                            color: castHelpButtonMouse.containsMouse
                                   ? Theme.surfaceHover : Theme.surface
                            border.width: 1
                            border.color: castHelpButtonMouse.containsMouse
                                          ? Theme.accent : Theme.borderSubtle

                            Text {
                                anchors.centerIn: parent
                                text: "Cast help"
                                color: castHelpButtonMouse.containsMouse
                                       ? Theme.accent : Theme.ink
                                font.pixelSize: 11
                                font.bold: true
                            }

                            MouseArea {
                                id: castHelpButtonMouse
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: {
                                    popup.save()
                                    castHelpPopup.openFor(null)
                                }
                            }
                        }
                    }
                }

                // --- Internet speed test ---------------------------------
                Rectangle {
                    Layout.fillWidth: true
                    Layout.leftMargin: 24
                    Layout.rightMargin: 24
                    implicitHeight: speedCol.implicitHeight + 28
                    radius: 10
                    color: "transparent"
                    border.width: 1
                    border.color: Theme.borderSubtle

                    ColumnLayout {
                        id: speedCol
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.top: parent.top
                        anchors.margins: 14
                        spacing: 10

                        Text {
                            text: "DIAGNOSTICS"
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            font.bold: true
                            font.letterSpacing: 1.2
                        }

                        Text {
                            Layout.fillWidth: true
                            text: "Measure your connection against Cloudflare. Download speed and latency are what streaming depends on."
                            color: Theme.inkMuted
                            font.pixelSize: 11
                            wrapMode: Text.WordWrap
                        }

                        // Unit choice. The result is measured in decimal
                        // megabits, which is how connections are sold; MiB/s is
                        // the unit the app already uses for torrent sizes, so a
                        // reader comparing the two can pick the matching one.
                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 8

                            Text {
                                Layout.fillWidth: true
                                text: "Show download speed in MiB/s instead of Mbps"
                                color: Theme.ink
                                font.pixelSize: 12
                            }

                            ThemedSwitch {
                                id: unitsSwitch
                                checked: popup.binaryUnitsValue
                                onToggled: {
                                    popup.binaryUnitsValue = checked
                                    popup.save()
                                }
                            }
                        }

                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 10

                            Rectangle {
                                width: 150
                                height: 34
                                radius: 8
                                color: SpeedTestStore.running
                                    ? Theme.surfaceHover
                                    : (speedMouse.containsMouse ? Theme.accentHover : Theme.accent)

                                Text {
                                    anchors.centerIn: parent
                                    text: SpeedTestStore.running ? "Testing\u2026" : "Run speed test"
                                    color: SpeedTestStore.running ? Theme.inkFaint : "white"
                                    font.pixelSize: 12
                                    font.bold: true
                                }

                                MouseArea {
                                    id: speedMouse
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    enabled: !SpeedTestStore.running
                                    cursorShape: SpeedTestStore.running
                                        ? Qt.ArrowCursor : Qt.PointingHandCursor
                                    onClicked: SpeedTestStore.run()
                                }
                            }

                            Item {
                                Layout.fillWidth: true
                                Layout.preferredHeight: 8
                                visible: SpeedTestStore.running

                                readonly property real fraction: SpeedTestStore.progress
                                    ? Math.max(0, Math.min(1, SpeedTestStore.progress.percent / 100))
                                    : 0

                                Rectangle {
                                    anchors.fill: parent
                                    radius: 4
                                    color: Theme.surface
                                    border.width: 1
                                    border.color: Theme.borderSubtle
                                }

                                Rectangle {
                                    anchors.left: parent.left
                                    anchors.top: parent.top
                                    anchors.bottom: parent.bottom
                                    width: Math.max(parent.height, parent.width * parent.fraction)
                                    radius: 4
                                    color: Theme.accent

                                    Behavior on width { NumberAnimation { duration: 180 } }
                                }
                            }
                        }

                        Text {
                            Layout.fillWidth: true
                            visible: SpeedTestStore.error.length > 0
                            text: SpeedTestStore.error
                            color: Theme.danger
                            font.pixelSize: 11
                            wrapMode: Text.WordWrap
                        }

                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 10
                            visible: SpeedTestStore.result !== null

                            Repeater {
                                model: [
                                    { "label": "Latency", "value": SpeedTestStore.latencyText() },
                                    {
                                        "label": "Jitter",
                                        "value": (SpeedTestStore.result
                                            && SpeedTestStore.result.jitterMs !== undefined)
                                            ? Math.round(SpeedTestStore.result.jitterMs) + " ms"
                                            : ""
                                    },
                                    { "label": "Download", "value": SpeedTestStore.downloadText() }
                                ]

                                delegate: Rectangle {
                                    required property var modelData
                                    Layout.fillWidth: true
                                    implicitHeight: tileCol.implicitHeight + 20
                                    radius: 8
                                    color: Theme.surface
                                    border.width: 1
                                    border.color: Theme.borderSubtle

                                    ColumnLayout {
                                        id: tileCol
                                        anchors.centerIn: parent
                                        spacing: 2

                                        Text {
                                            Layout.alignment: Qt.AlignHCenter
                                            text: modelData.label
                                            color: Theme.inkFaint
                                            font.pixelSize: 10
                                            font.bold: true
                                        }
                                        Text {
                                            Layout.alignment: Qt.AlignHCenter
                                            text: modelData.value
                                            color: Theme.accent
                                            font.pixelSize: 15
                                            font.bold: true
                                        }
                                    }
                                }
                            }
                        }

                        Text {
                            Layout.fillWidth: true
                            visible: SpeedTestStore.result !== null
                            text: SpeedTestStore.verdictText()
                            color: Theme.inkMuted
                            font.pixelSize: 11
                            wrapMode: Text.WordWrap
                        }
                    }
                }
            }
        }

        // --- Footer -----------------------------------------------------
        //
        // Only as tall as its contents, and only present at all when there is
        // a message to show. With the Done button gone the footer would
        // otherwise be a 60px strip of nothing at the bottom of the popup.
        Rectangle {
            Layout.fillWidth: true
            Layout.preferredHeight: status.text.length > 0 ? 60 : 0
            visible: status.text.length > 0
            color: Theme.surfaceRaised

            Rectangle {
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.top: parent.top
                height: 1
                color: Theme.borderSubtle
            }

            Text {
                id: status
                anchors.left: parent.left
                anchors.leftMargin: 24
                anchors.right: restartButton.visible ? restartButton.left : parent.right
                anchors.rightMargin: restartButton.visible ? 12 : 24
                anchors.verticalCenter: parent.verticalCenter
                color: Theme.danger
                font.pixelSize: 11
                elide: Text.ElideRight
            }

            // Sits beside the streaming-mode message rather than inside the
            // STREAMING card: the footer is where the outcome of the change is
            // reported, so the way to act on it belongs there too.
            Rectangle {
                id: restartButton
                anchors.right: parent.right
                anchors.rightMargin: 24
                anchors.verticalCenter: parent.verticalCenter
                width: 110
                height: 32
                radius: 8
                visible: popup.restartOffered
                color: restartMouse.containsMouse ? Theme.accentHover : Theme.accent

                Text {
                    anchors.centerIn: parent
                    text: "Restart now"
                    color: "white"
                    font.pixelSize: 12
                    font.bold: true
                }

                MouseArea {
                    id: restartMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: popup.backend.restartApp()
                }
            }

            // Changes save as they happen, so the footer only carries status.
            // The header's close button (and Escape / outside-click) dismisses
            // the popup.
        }
    }
}