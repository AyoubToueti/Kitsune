import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import com.kitsune.app

Item {
    id: bar

    property var player: null
    property var backend: null
    property string playingUrl: ""
    // The streaming torrent's id (negative for local files). RAM streams
    // refuse the scrub preview: every preview seek downloads a 32 MiB window
    // of the shared RAM buffer at the hovered position, stealing bandwidth
    // from real playback and churning the buffer with data nobody watches.
    property int torrentId: -1
    property bool fullscreen: false
    property var chapterList: []
    property bool showRemainingTime: false
    property bool timelineOnly: false
    // Live transfer stats for the playing stream: the camelCase
    // TorrentProgress JSON the backend emits from `getTorrentStats`
    // (downloadMbps, peersLive, peersConnecting, peersQueued, state, ...).
    // Null for local files, which hides the transfer chips -- a local file
    // has no swarm, and its whole timeline is already on disk.
    property var torrentStats: null
    // Which file of the torrent is playing and the torrent's file list, for
    // the "cached X / Y" chip (classic disk streaming only). The engine
    // reports per-file done-bytes but not per-file totals, so the total has
    // to come from the list.
    property int fileIdx: -1
    property var files: []

    // --- Casting state --------------------------------------------------
    // The backend owns the actual renderer session; these properties only
    // mirror it for the popup and the cast button.
    property bool castActive: false
    property bool castDiscovering: false
    property bool castBusy: false
    property string castDeviceName: ""
    property string castPendingName: ""
    property string castError: ""
    property string castWarning: ""
    property bool castReachable: false
    property string castLanIp: ""
    property int castPort: 0
    property string castTestUrl: ""
    property string castHelpSummary: ""
    property var castHelpCommands: []
    property string castManualLocation: ""
    property var castDevices: []
    property var castAudioTracks: []
    property string castAudioId: "auto"
    property var castSubtitleTracks: []
    property string castSubtitleId: "auto"
    property bool castTracksLoading: false
    property string castTracksError: ""
    // True once `backend.getCastTracks(...)` has actually been called for the
    // current file. Distinguishes "we haven't asked yet" from "we asked and
    // found nothing" -- without it the popup flashed "No audio tracks found"
    // while the file's metadata was still being fetched.
    property bool castTracksRequested: false
    // "torrentId:fileIdx" of the file the current tracks belong to, so
    // reopening the popup for the SAME file doesn't re-request and flicker.
    property string castTracksLoadedFor: ""
    // True while the "Connect by URL" panel is expanded. Collapsed by default
    // so discovered devices are the obvious primary action.
    property bool castUrlExpanded: false
    // Live renderer state, refreshed by `getCastStatus()` while a cast is up.
    // These keep the HUD and the overlay reading from one source of truth.
    property bool castConnecting: false
    property real castPosition: 0
    property real castDuration: 0
    property bool castPaused: false
    property int castVolume: 100
    property bool castMuted: false
    property bool castVolumeSupported: true
    property bool castStatusPending: false
    property real castDisplayPosition: 0
    property real castClockAnchor: 0
    property double castClockStartedAt: 0
    property double castStatusGuardUntil: 0
    // The local position saved when the cast began, used if the TV never
    // reports a clock. `castResumeOnStop` distinguishes "Stop Casting" from
    // teardown: navigation must not resurrect a local player it just closed.
    property real castStartPosition: 0
    property real castLastPosition: 0
    property bool castResumeOnStop: false
    property bool castLocalStopped: false

    // Derived state that drives the tracks section of the popup. Five values:
    //   waiting  -- no file metadata yet, nothing has been asked for
    //   loading  -- request in flight
    //   failed   -- the request errored
    //   empty    -- requested and returned zero tracks in BOTH sections
    //   ready    -- requested and at least one section has data
    readonly property string castTracksState: {
        if (bar.castTracksError.length > 0) return "failed"
        if (bar.castTracksLoading) return "loading"
        if (!bar.castTracksRequested) return "waiting"
        if (bar.castAudioTracks.length === 0
                && bar.castSubtitleTracks.length === 0) return "empty"
        return "ready"
    }

    signal openSettings()
    signal toggleFullscreen()
    signal triggerOSD(string icon, string label)
    signal skipIntro()
    signal skipEnding()
    signal openInfo()

    // In timeline-only mode (a seek while the rest of the UI is hidden) just
    // the seek row shows, so the bar is shorter.
    implicitHeight: bar.timelineOnly ? 40 : 80
    property int tick: 0

    // True while the pointer is anywhere over the bar, so the page can keep
    // the UI awake instead of hiding it from under the cursor.
    readonly property bool hovered: barHover.hovered
    HoverHandler { id: barHover }

    Timer {
        id: castPoll
        interval: 1000
        repeat: true
        running: bar.castActive
        triggeredOnStart: true
        onTriggered: {
            if (bar.backend !== null && !bar.castStatusPending) {
                bar.castStatusPending = true
                bar.backend.getCastStatus()
            }
        }
    }

    Timer {
        id: castClock
        interval: 250
        repeat: true
        running: bar.castActive
        triggeredOnStart: true
        onTriggered: bar.tickCastClock()
    }

    Timer {
        id: castErrorClear
        interval: 8000
        repeat: false
        onTriggered: if (bar.castActive || bar.castConnecting) bar.castError = ""
    }

    // When the popup is open and file metadata changes (fileIdx/torrentId go
    // non-negative, or a different file is picked), pick up the track load
    // that was skipped earlier. `loadCastTracks()` itself guards on readiness
    // and skips only if the same file's tracks are already loaded.
    onFileIdxChanged: {
        if (castPopup.visible) bar.loadCastTracks()
    }
    onTorrentIdChanged: {
        if (castPopup.visible) bar.loadCastTracks()
    }

    Popup {
        id: castPopup
        // Parent to the window overlay so the popup is NOT clipped by the
        // watch modal / video container it lives inside.
        parent: Overlay.overlay

        // Cache the button's position in overlay coordinates.
        //
        // `mapToItem()` does NOT create reactive dependencies -- a binding
        // on it evaluates once and then sticks at a stale value, which made
        // the popup appear at a random position that drifted whenever the
        // window happened to resize. A polling timer keeps it glued to the
        // button while the popup is visible.
        property point btnPos: Qt.point(0, 0)

        function refreshBtnPos() {
            if (!castPopup.parent || !castButton) return
            const p = castButton.mapToItem(castPopup.parent, 0, 0)
            if (Math.abs(btnPos.x - p.x) > 0.5
                    || Math.abs(btnPos.y - p.y) > 0.5) {
                btnPos = p
            }
        }

        readonly property real maxAbove: castPopup.parent
            ? Math.max(260, btnPos.y - 24)
            : 420

        // Anchor the popup so its right edge aligns with the cast button's
        // right edge and its bottom edge sits 12px above the button's top.
        // Clamp both edges to the overlay bounds so a resize can never push
        // the popup off-screen.
        x: castPopup.parent
            ? Math.max(12, Math.min(castPopup.parent.width - width - 12,
                                    btnPos.x + castButton.width - width))
            : 12
        y: castPopup.parent
            ? Math.max(12, btnPos.y - height - 12)
            : 12
        width: 348
        height: Math.min(maxAbove,
                         Math.max(240, castColumn.implicitHeight + 24))
        modal: true
        focus: true
        closePolicy: Popup.CloseOnEscape | Popup.CloseOnPressOutside
        background: Rectangle {
            radius: 14
            color: Theme.surfaceRaised
            border.width: 1
            border.color: Theme.borderSubtle
        }
        padding: 12

        // Poll while visible. `mapToItem()` doesn't emit notifications on
        // its own, so without this the popup stays at whatever position the
        // button happened to occupy when the binding first evaluated.
        Timer {
            interval: 100
            repeat: true
            running: castPopup.visible
            onTriggered: castPopup.refreshBtnPos()
        }

        onOpened: {
            refreshBtnPos()
            // Retry next frame in case the modal is still laying out when
            // the popup becomes visible.
            Qt.callLater(refreshBtnPos)
        }

        onClosed: bar.castUrlExpanded = false

        contentItem: ColumnLayout {
            id: castColumn
            width: castPopup.availableWidth
            height: castPopup.availableHeight
            spacing: 0

            // ============================================================
            // FIXED HEADER
            // ============================================================
            RowLayout {
                Layout.fillWidth: true
                Layout.bottomMargin: 8
                spacing: 8

                Text {
                    Layout.fillWidth: true
                    text: "Cast"
                    color: Theme.ink
                    font.pixelSize: 12
                    font.bold: true
                }

                Rectangle {
                    Layout.preferredWidth: 22
                    Layout.preferredHeight: 22
                    radius: 6
                    color: closePopupMouse.containsMouse
                           ? Theme.glassFillHover : "transparent"

                    Text {
                        anchors.centerIn: parent
                        text: "\u2715"
                        color: closePopupMouse.containsMouse
                               ? Theme.accent : Theme.inkMuted
                        font.pixelSize: 11
                    }

                    MouseArea {
                        id: closePopupMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: castPopup.close()
                    }
                }
            }

            // ============================================================
            // FIXED STATUS CARD (casting / connecting)
            // ============================================================
            Rectangle {
                visible: bar.castActive || bar.castConnecting
                Layout.fillWidth: true
                Layout.bottomMargin: 8
                height: 54
                radius: 10
                color: Theme.surfaceSunken
                border.width: 1
                border.color: Theme.borderSubtle

                RowLayout {
                    anchors.fill: parent
                    anchors.leftMargin: 10
                    anchors.rightMargin: 10
                    spacing: 10

                    Rectangle {
                        Layout.preferredWidth: 30
                        Layout.preferredHeight: 30
                        radius: 8
                        color: Qt.rgba(Theme.accent.r, Theme.accent.g,
                                       Theme.accent.b, 0.12)
                        border.width: 1
                        border.color: Qt.rgba(Theme.accent.r, Theme.accent.g,
                                              Theme.accent.b, 0.35)

                        PlayerIcon {
                            anchors.centerIn: parent
                            kind: "cast"
                            color: Theme.accent
                            width: 14; height: 14
                        }
                    }

                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: 2

                        RowLayout {
                            spacing: 6
                            Layout.fillWidth: true

                            Rectangle {
                                Layout.preferredWidth: 6
                                Layout.preferredHeight: 6
                                radius: 3
                                Layout.alignment: Qt.AlignVCenter
                                color: bar.castActive
                                       ? Theme.healthGreen : Theme.healthYellow

                                SequentialAnimation on opacity {
                                    running: bar.castConnecting
                                    loops: Animation.Infinite
                                    NumberAnimation { from: 1; to: 0.35; duration: 700 }
                                    NumberAnimation { from: 0.35; to: 1; duration: 700 }
                                }
                            }

                            Text {
                                Layout.fillWidth: true
                                text: bar.castDeviceName.length > 0
                                      ? bar.castDeviceName
                                      : (bar.castConnecting
                                         ? "Connecting…" : "Casting")
                                color: Theme.ink
                                font.pixelSize: 12
                                font.bold: true
                                elide: Text.ElideRight
                            }
                        }

                        Text {
                            Layout.fillWidth: true
                            text: bar.castActive
                                  ? (bar.castReachable
                                     ? "Connected"
                                     : (bar.castWarning.length > 0
                                        ? "Waiting (firewall?)"
                                        : "Waiting for renderer…"))
                                  : "Connecting…"
                            color: bar.castActive
                                   ? (bar.castReachable ? Theme.accent
                                      : (bar.castWarning.length > 0
                                         ? Theme.danger : Theme.inkMuted))
                                   : Theme.inkMuted
                            font.pixelSize: 10
                            elide: Text.ElideRight
                        }
                    }

                    Rectangle {
                        Layout.preferredWidth: castStopLabel.implicitWidth + 18
                        Layout.preferredHeight: 26
                        radius: 7
                        color: castStopMouse.containsMouse
                               ? Qt.rgba(0.94, 0.33, 0.31, 0.14)
                               : "transparent"
                        border.width: 1
                        border.color: castStopMouse.containsMouse
                                      ? Theme.danger : Theme.borderSubtle

                        Text {
                            id: castStopLabel
                            anchors.centerIn: parent
                            text: bar.castBusy ? "Stopping…"
                                  : (bar.castConnecting ? "Cancel" : "Stop")
                            color: castStopMouse.containsMouse
                                   ? Theme.danger : Theme.inkMuted
                            font.pixelSize: 10
                            font.bold: true
                        }

                        MouseArea {
                            id: castStopMouse
                            anchors.fill: parent
                            hoverEnabled: true
                            enabled: !bar.castBusy
                            cursorShape: Qt.PointingHandCursor
                            onClicked: bar.stopCast()
                        }
                    }
                }
            }

            // ============================================================
            // FIXED ERROR / WARNING / BRIDGE INFO (when present)
            // ============================================================
            ColumnLayout {
                visible: bar.castError.length > 0
                         || bar.castWarning.length > 0
                         || (bar.castActive
                             && bar.castWarning.length > 0
                             && bar.castTestUrl.length > 0)
                Layout.fillWidth: true
                Layout.bottomMargin: 8
                spacing: 4

                Text {
                    visible: bar.castError.length > 0
                    Layout.fillWidth: true
                    text: bar.castError
                    color: Theme.danger
                    font.pixelSize: 10
                    wrapMode: Text.WordWrap
                }

                Text {
                    visible: bar.castWarning.length > 0
                    Layout.fillWidth: true
                    text: bar.castWarning
                    color: Theme.danger
                    font.pixelSize: 10
                    wrapMode: Text.WordWrap
                }

                Text {
                    visible: bar.castWarning.length > 0
                             && bar.castHelpCommands.length > 0
                    text: "Firewall help"
                    color: castHelpMouse.containsMouse
                           ? Theme.accent : Theme.inkMuted
                    font.pixelSize: 10
                    font.bold: true

                    MouseArea {
                        id: castHelpMouse
                        anchors.fill: parent
                        anchors.margins: -4
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: bar.openCastHelpWithNetwork()
                    }
                }

                ColumnLayout {
                    visible: bar.castActive
                             && bar.castWarning.length > 0
                             && bar.castTestUrl.length > 0
                    Layout.fillWidth: true
                    spacing: 3

                    Text {
                        Layout.fillWidth: true
                        text: "Bridge: " + bar.castLanIp + ":" + bar.castPort
                        color: Theme.inkMuted
                        font.pixelSize: 10
                    }

                    TextEdit {
                        Layout.fillWidth: true
                        Layout.preferredHeight: Math.max(12, contentHeight)
                        text: bar.castTestUrl
                        readOnly: true
                        selectByMouse: true
                        wrapMode: TextEdit.WrapAnywhere
                        color: Theme.ink
                        font.pixelSize: 9
                        font.family: "monospace"
                    }

                    Text {
                        Layout.fillWidth: true
                        text: "Open this URL from the renderer's network "
                              + "to test the firewall."
                        color: Theme.inkFaint
                        font.pixelSize: 9
                        wrapMode: Text.WordWrap
                    }
                }
            }

            // ============================================================
            // SCROLLABLE MIDDLE (devices + tracks OR unified error)
            // ============================================================
            Flickable {
                id: castFlick
                Layout.fillWidth: true
                Layout.fillHeight: true
                // Cap the scrollable area so a long track list doesn't grow
                // the popup to the top of the window. When the popup is
                // clamped by `maxAbove`, `fillHeight: true` shrinks this
                // further and keeps the fixed footer visible.
                Layout.preferredHeight: Math.min(castScrollColumn.implicitHeight, 320)
                contentWidth: width
                contentHeight: castScrollColumn.implicitHeight
                clip: true
                boundsBehavior: Flickable.StopAtBounds
                ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

                Column {
                    id: castScrollColumn
                    width: castFlick.width
                    spacing: 10

                    // --- Device section (only when not casting) ---------
                    Column {
                        visible: !bar.castActive && !bar.castConnecting
                        width: parent.width
                        spacing: 4

                        RowLayout {
                            width: parent.width
                            spacing: 8

                            Text {
                                text: "ON THIS NETWORK"
                                color: Theme.inkFaint
                                font.pixelSize: 9
                                font.bold: true
                                font.letterSpacing: 1.0
                            }
                            Item { Layout.fillWidth: true }
                            Text {
                                visible: !bar.castDiscovering && !bar.castBusy
                                text: "Refresh"
                                color: castRefreshMouse.containsMouse
                                       ? Theme.accent : Theme.inkMuted
                                font.pixelSize: 10
                                font.bold: true

                                MouseArea {
                                    id: castRefreshMouse
                                    anchors.fill: parent
                                    anchors.margins: -4
                                    hoverEnabled: true
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: bar.discoverCasts()
                                }
                            }
                        }

                        // Populated device list
                        Column {
                            visible: bar.castDevices.length > 0
                                     && !bar.castDiscovering && !bar.castBusy
                            width: parent.width
                            spacing: 2

                            Repeater {
                                model: bar.castDevices

                                delegate: Rectangle {
                                    id: castDeviceRow
                                    required property var modelData
                                    width: parent.width
                                    height: 44
                                    radius: 10
                                    color: castDeviceMouse.containsMouse
                                           ? Theme.glassFillHover : "transparent"

                                    readonly property string hostLabel: {
                                        const loc = String(modelData.location || "")
                                        const m = loc.match(/\/\/([^\/:]+)/)
                                        return m && m[1] ? m[1] : ""
                                    }
                                    readonly property bool isChromecast:
                                        modelData.protocol === "chromecast"

                                    Row {
                                        anchors.fill: parent
                                        anchors.leftMargin: 8
                                        anchors.rightMargin: 8
                                        anchors.topMargin: 5
                                        anchors.bottomMargin: 5
                                        spacing: 10

                                        Rectangle {
                                            width: 34; height: 34; radius: 9
                                            anchors.verticalCenter: parent.verticalCenter
                                            color: Theme.surface
                                            border.width: 1
                                            border.color: castDeviceMouse.containsMouse
                                                          ? Qt.rgba(Theme.accent.r,
                                                                    Theme.accent.g,
                                                                    Theme.accent.b, 0.35)
                                                          : Theme.borderSubtle

                                            PlayerIcon {
                                                anchors.centerIn: parent
                                                kind: "cast"
                                                color: castDeviceMouse.containsMouse
                                                       ? Theme.accent : Theme.inkMuted
                                                width: 16; height: 16
                                            }
                                        }

                                        Column {
                                            anchors.verticalCenter: parent.verticalCenter
                                            width: parent.width - 34 - 10
                                                  - signalBox.width - 10
                                            spacing: 2

                                            RowLayout {
                                                width: parent.width
                                                spacing: 6

                                                Text {
                                                    Layout.fillWidth: true
                                                    text: modelData.name || "Unnamed device"
                                                    color: Theme.ink
                                                    font.pixelSize: 12
                                                    font.bold: true
                                                    elide: Text.ElideRight
                                                }

                                                Rectangle {
                                                    visible: isChromecast
                                                    Layout.preferredHeight: 14
                                                    Layout.alignment: Qt.AlignVCenter
                                                    radius: 4
                                                    color: Qt.rgba(0.43, 0.81, 0.59, 0.08)
                                                    border.width: 1
                                                    border.color: Qt.rgba(0.43, 0.81, 0.59, 0.35)
                                                    implicitWidth: badgeText.implicitWidth + 8

                                                    Text {
                                                        id: badgeText
                                                        anchors.centerIn: parent
                                                        text: "Chromecast"
                                                        color: Theme.healthGreen
                                                        font.pixelSize: 8
                                                        font.bold: true
                                                        font.letterSpacing: 0.4
                                                    }
                                                }
                                            }

                                            Text {
                                                width: parent.width
                                                text: (isChromecast ? "Chromecast" : "DLNA")
                                                      + (hostLabel.length > 0
                                                         ? "  ·  " + hostLabel : "")
                                                color: Theme.inkFaint
                                                font.pixelSize: 10
                                                elide: Text.ElideRight
                                            }
                                        }

                                        Row {
                                            id: signalBox
                                            anchors.verticalCenter: parent.verticalCenter
                                            spacing: 2
                                            Repeater {
                                                model: 4
                                                Rectangle {
                                                    required property int index
                                                    width: 3
                                                    height: 3 + index * 3
                                                    radius: 1
                                                    color: Theme.inkFaint
                                                    opacity: 0.45
                                                }
                                            }
                                        }
                                    }

                                    MouseArea {
                                        id: castDeviceMouse
                                        anchors.fill: parent
                                        hoverEnabled: true
                                        enabled: !bar.castBusy
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: bar.startCast(modelData.location,
                                                                 modelData.name || "")
                                    }
                                }
                            }
                        }

                        Text {
                            visible: bar.castDiscovering
                            text: "Searching for cast devices…"
                            color: Theme.inkMuted
                            font.pixelSize: 11
                        }

                        Text {
                            visible: bar.castBusy && !bar.castDiscovering
                            text: bar.castActive ? "Stopping…" : "Connecting…"
                            color: Theme.inkMuted
                            font.pixelSize: 11
                        }

                        Text {
                            visible: !bar.castDiscovering && !bar.castBusy
                                     && bar.castDevices.length === 0
                                     && bar.castError.length === 0
                                     && bar.castWarning.length === 0
                            width: parent.width
                            text: "No cast devices found. Keep the TV or renderer "
                                  + "on the same network and refresh."
                            color: Theme.inkMuted
                            font.pixelSize: 11
                            wrapMode: Text.WordWrap
                        }
                    }

                    // --- Unified failure block (replaces both track sections)
                    Column {
                        visible: bar.castTracksState === "failed"
                        width: parent.width
                        topPadding: 14
                        bottomPadding: 10
                        spacing: 8

                        Text {
                            width: parent.width
                            text: "Couldn't read tracks"
                            color: Theme.danger
                            font.pixelSize: 12
                            font.bold: true
                            horizontalAlignment: Text.AlignHCenter
                        }

                        Text {
                            width: parent.width
                            text: "The file's audio and subtitle info could not be parsed.\n"
                                  + "You can still cast — the device will pick defaults."
                            color: Theme.inkMuted
                            font.pixelSize: 10
                            horizontalAlignment: Text.AlignHCenter
                            wrapMode: Text.WordWrap
                            lineHeight: 1.35
                        }

                        Item {
                            width: parent.width
                            height: 30

                            Rectangle {
                                anchors.centerIn: parent
                                height: 28
                                radius: 7
                                color: retryMouse.containsMouse
                                       ? Theme.surfaceHover : "transparent"
                                border.width: 1
                                border.color: retryMouse.containsMouse
                                              ? Theme.accent : Theme.borderSubtle
                                implicitWidth: retryText.implicitWidth + 22

                                Text {
                                    id: retryText
                                    anchors.centerIn: parent
                                    text: "Try again"
                                    color: retryMouse.containsMouse
                                           ? Theme.accent : Theme.ink
                                    font.pixelSize: 10
                                    font.bold: true
                                }

                                MouseArea {
                                    id: retryMouse
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: bar.loadCastTracks()
                                }
                            }
                        }
                    }

                    // --- Audio section (hidden on failure) ---------------
                    Column {
                        id: castAudioSection
                        visible: bar.castTracksState !== "failed"
                        width: parent.width
                        spacing: 4

                        RowLayout {
                            width: parent.width
                            spacing: 8
                            Text {
                                text: "AUDIO"
                                color: Theme.inkFaint
                                font.pixelSize: 9
                                font.bold: true
                                font.letterSpacing: 1.0
                            }
                            Item { Layout.fillWidth: true }
                            Text {
                                visible: bar.castTracksState === "waiting"
                                         || bar.castTracksState === "loading"
                                         || (bar.castActive
                                             && (bar.castTracksState === "ready"
                                                 || bar.castTracksState === "empty"))
                                text: {
                                    if (bar.castTracksState === "waiting")
                                        return "Waiting for file"
                                    if (bar.castTracksState === "loading")
                                        return "Reading tracks…"
                                    if (bar.castActive
                                            && (bar.castTracksState === "ready"
                                                || bar.castTracksState === "empty"))
                                        return "Changes live"
                                    return ""
                                }
                                color: Theme.inkFaint
                                font.pixelSize: 10
                                font.weight: Font.Medium
                            }
                        }

                        // Skeleton (waiting or loading)
                        Column {
                            visible: bar.castTracksState === "waiting"
                                     || bar.castTracksState === "loading"
                            width: parent.width
                            spacing: 2

                            CastTrackSkeleton {}
                            CastTrackSkeleton {}
                        }

                        // Ready/empty + audio tracks present
                        Column {
                            visible: (bar.castTracksState === "ready"
                                      || bar.castTracksState === "empty")
                                     && bar.castAudioTracks.length > 0
                            width: parent.width
                            spacing: 2

                            Repeater {
                                model: bar.castAudioTracks

                                delegate: CastTrackRow {
                                    required property var modelData
                                    track: modelData
                                    selected: bar.castAudioId === modelData.id
                                    onClicked: bar.selectCastAudio(modelData.id)
                                }
                            }
                        }

                        // Ready/empty + no audio tracks at all
                        Text {
                            visible: (bar.castTracksState === "ready"
                                      || bar.castTracksState === "empty")
                                     && bar.castAudioTracks.length === 0
                            text: "No audio tracks found."
                            color: Theme.inkMuted
                            font.pixelSize: 10
                        }
                    }

                    // --- Subtitles section (hidden on failure) -----------
                    Column {
                        id: castSubtitleSection
                        visible: bar.castTracksState !== "failed"
                        width: parent.width
                        spacing: 4

                        RowLayout {
                            width: parent.width
                            spacing: 8
                            Text {
                                text: "SUBTITLES"
                                color: Theme.inkFaint
                                font.pixelSize: 9
                                font.bold: true
                                font.letterSpacing: 1.0
                            }
                            Item { Layout.fillWidth: true }
                            Text {
                                visible: bar.castActive
                                         && (bar.castTracksState === "ready"
                                             || bar.castTracksState === "empty")
                                text: "Changes live"
                                color: Theme.inkFaint
                                font.pixelSize: 10
                                font.weight: Font.Medium
                            }
                        }

                        // Skeleton (waiting or loading)
                        Column {
                            visible: bar.castTracksState === "waiting"
                                     || bar.castTracksState === "loading"
                            width: parent.width
                            spacing: 2

                            CastTrackSkeleton {}
                            CastTrackSkeleton {}
                        }

                        // Ready/empty + Off option + tracks
                        Column {
                            visible: bar.castTracksState === "ready"
                                     || bar.castTracksState === "empty"
                            width: parent.width
                            spacing: 2

                            Rectangle {
                                width: parent.width
                                height: 38
                                radius: 8
                                color: bar.castSubtitleId === "off"
                                       ? Qt.rgba(Theme.accent.r, Theme.accent.g,
                                                 Theme.accent.b, 0.08)
                                       : (offMouse.containsMouse
                                          ? Theme.glassFillHover : "transparent")
                                border.width: bar.castSubtitleId === "off" ? 1 : 0
                                border.color: Qt.rgba(Theme.accent.r, Theme.accent.g,
                                                      Theme.accent.b, 0.35)

                                Row {
                                    anchors.left: parent.left
                                    anchors.leftMargin: 8
                                    anchors.verticalCenter: parent.verticalCenter
                                    spacing: 9

                                    Rectangle {
                                        width: 14; height: 14; radius: 7
                                        anchors.verticalCenter: parent.verticalCenter
                                        color: bar.castSubtitleId === "off"
                                               ? Theme.accent : "transparent"
                                        border.width: 1.5
                                        border.color: bar.castSubtitleId === "off"
                                                      ? Theme.accent
                                                      : Theme.borderSubtle

                                        Rectangle {
                                            visible: bar.castSubtitleId === "off"
                                            anchors.centerIn: parent
                                            width: 5; height: 5; radius: 2.5
                                            color: Theme.surfaceRaised
                                        }
                                    }

                                    Text {
                                        anchors.verticalCenter: parent.verticalCenter
                                        text: "Off"
                                        color: bar.castSubtitleId === "off"
                                               ? Theme.accent : Theme.ink
                                        font.pixelSize: 11
                                        font.weight: Font.Medium
                                    }
                                }

                                MouseArea {
                                    id: offMouse
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: bar.selectCastSubtitle("off")
                                }
                            }

                            Repeater {
                                model: bar.castSubtitleTracks

                                delegate: CastTrackRow {
                                    required property var modelData
                                    track: modelData
                                    selected: bar.castSubtitleId === modelData.id
                                    isSubtitle: true
                                    onClicked: bar.selectCastSubtitle(modelData.id)
                                }
                            }

                            Text {
                                visible: bar.castSubtitleTracks.length === 0
                                text: "No subtitle tracks found."
                                color: Theme.inkMuted
                                font.pixelSize: 10
                                topPadding: 4
                            }
                        }
                    }
                }
            }

            // ============================================================
            // FIXED FOOTER — Connect by URL + Help always visible
            // ============================================================
            Rectangle {
                Layout.fillWidth: true
                Layout.topMargin: 8
                height: 1
                color: Theme.borderSubtle
            }

            RowLayout {
                Layout.fillWidth: true
                Layout.topMargin: 8
                spacing: 10

                Text {
                    visible: !bar.castActive && !bar.castConnecting
                    text: (bar.castUrlExpanded ? "\u25be " : "\u25b8 ")
                          + "Connect by URL"
                    color: urlToggleMouse.containsMouse
                           ? Theme.accent : Theme.inkMuted
                    font.pixelSize: 10
                    font.bold: true

                    MouseArea {
                        id: urlToggleMouse
                        anchors.fill: parent
                        anchors.margins: -4
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: bar.castUrlExpanded = !bar.castUrlExpanded
                    }
                }

                Item { Layout.fillWidth: true }

                Text {
                    text: "Help"
                    color: footerHelpMouse.containsMouse
                           ? Theme.accent : Theme.inkMuted
                    font.pixelSize: 10
                    font.bold: true

                    MouseArea {
                        id: footerHelpMouse
                        anchors.fill: parent
                        anchors.margins: -4
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: bar.openCastHelp()
                    }
                }
            }

            // Expanded URL row (still in fixed footer)
            RowLayout {
                visible: bar.castUrlExpanded
                         && !bar.castActive && !bar.castConnecting
                Layout.fillWidth: true
                Layout.topMargin: 8
                spacing: 6

                TextField {
                    id: castManualField
                    Layout.fillWidth: true
                    height: 30
                    color: Theme.ink
                    placeholderText: "chromecast://192.168.1.20:8009 "
                                     + "or http://192.168.1.20:49152/description.xml"
                    placeholderTextColor: Theme.inkFaint
                    font.pixelSize: 10
                    text: bar.castManualLocation
                    onTextChanged: bar.castManualLocation = text
                    onAccepted: bar.startManualCast()
                    background: Rectangle {
                        radius: 6
                        color: Theme.surface
                        border.width: 1
                        border.color: castManualField.activeFocus
                                      ? Theme.accent : Theme.borderSubtle
                    }
                }

                Rectangle {
                    id: castManualButton
                    Layout.preferredWidth: 64
                    Layout.preferredHeight: 30
                    radius: 6
                    color: castManualMouse.containsMouse
                           ? Theme.surfaceHover : "transparent"
                    border.width: 1
                    border.color: castManualMouse.containsMouse
                                  ? Theme.accent : Theme.borderSubtle

                    Text {
                        anchors.centerIn: parent
                        text: "Connect"
                        color: castManualMouse.containsMouse
                               ? Theme.accent : Theme.ink
                        font.pixelSize: 10
                        font.bold: true
                    }

                    MouseArea {
                        id: castManualMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: bar.startManualCast()
                    }
                }
            }
        }
    }

    // Track row delegate shared by the audio and subtitle lists. Fields the
    // backend doesn't yet send (codec, channels, source, isDefault, ...) are
    // optional -- the meta line and badge simply disappear when absent.
    component CastTrackRow: Rectangle {
        id: trackRow

        property var track: null
        property bool selected: false
        property bool isSubtitle: false
        signal clicked()

        width: parent ? parent.width : 0
        height: 38
        radius: 8
        color: selected
               ? Qt.rgba(Theme.accent.r, Theme.accent.g, Theme.accent.b, 0.08)
               : (rowMouse.containsMouse ? Theme.glassFillHover : "transparent")
        border.width: selected ? 1 : 0
        border.color: Qt.rgba(Theme.accent.r, Theme.accent.g, Theme.accent.b, 0.35)

        RowLayout {
            anchors.fill: parent
            anchors.leftMargin: 8
            anchors.rightMargin: 8
            spacing: 9

            // Radio indicator
            Rectangle {
                Layout.preferredWidth: 14
                Layout.preferredHeight: 14
                Layout.alignment: Qt.AlignVCenter
                radius: 7
                color: trackRow.selected ? Theme.accent : "transparent"
                border.width: 1.5
                border.color: trackRow.selected
                              ? Theme.accent : Theme.borderSubtle

                Rectangle {
                    visible: trackRow.selected
                    anchors.centerIn: parent
                    width: 5; height: 5; radius: 2.5
                    color: Theme.surfaceRaised
                }
            }

            ColumnLayout {
                Layout.fillWidth: true
                Layout.alignment: Qt.AlignVCenter
                spacing: 1

                RowLayout {
                    Layout.fillWidth: true
                    spacing: 6

                    Text {
                        Layout.fillWidth: true
                        text: trackRow.track
                              ? (trackRow.track.label || "Track") : ""
                        color: trackRow.selected ? Theme.accent : Theme.ink
                        font.pixelSize: 11
                        font.weight: Font.Medium
                        elide: Text.ElideRight
                    }

                    Row {
                        id: badgeRow
                        spacing: 4
                        Layout.alignment: Qt.AlignVCenter

                        // Default badge
                        Rectangle {
                            visible: !!(trackRow.track
                                        && trackRow.track.isDefault === true)
                            height: 14
                            radius: 4
                            color: Qt.rgba(Theme.accent.r, Theme.accent.g,
                                           Theme.accent.b, 0.10)
                            border.width: 1
                            border.color: Qt.rgba(Theme.accent.r, Theme.accent.g,
                                                  Theme.accent.b, 0.40)
                            implicitWidth: defaultText.implicitWidth + 8

                            Text {
                                id: defaultText
                                anchors.centerIn: parent
                                text: "Default"
                                color: Theme.accent
                                font.pixelSize: 8
                                font.bold: true
                                font.letterSpacing: 0.4
                            }
                        }

                        // SDH badge (subtitles only)
                        Rectangle {
                            visible: trackRow.isSubtitle
                                     && !!(trackRow.track
                                           && trackRow.track.isSDH === true)
                            height: 14
                            radius: 4
                            color: "transparent"
                            border.width: 1
                            border.color: Theme.borderSubtle
                            implicitWidth: sdhText.implicitWidth + 8

                            Text {
                                id: sdhText
                                anchors.centerIn: parent
                                text: "SDH"
                                color: Theme.inkMuted
                                font.pixelSize: 8
                                font.bold: true
                                font.letterSpacing: 0.4
                            }
                        }

                        // Forced badge (subtitles only)
                        Rectangle {
                            visible: trackRow.isSubtitle
                                     && !!(trackRow.track
                                           && trackRow.track.isForced === true)
                            height: 14
                            radius: 4
                            color: Qt.rgba(0.95, 0.79, 0.30, 0.08)
                            border.width: 1
                            border.color: Qt.rgba(0.95, 0.79, 0.30, 0.35)
                            implicitWidth: forcedText.implicitWidth + 8

                            Text {
                                id: forcedText
                                anchors.centerIn: parent
                                text: "Forced"
                                color: Theme.healthYellow
                                font.pixelSize: 8
                                font.bold: true
                                font.letterSpacing: 0.4
                            }
                        }
                    }
                }

                // Meta line: codec/channels/source for audio, format/source
                // for subtitles. Hidden if the backend didn't send any of
                // these fields.
                Text {
                    readonly property string metaText: {
                        const t = trackRow.track
                        if (!t) return ""
                        const parts = []
                        if (t.codec) parts.push(t.codec)
                        if (t.channels) parts.push(t.channels)
                        if (t.format) parts.push(t.format)
                        if (t.source) parts.push(t.source)
                        return parts.join("  ·  ")
                    }
                    visible: metaText.length > 0
                    Layout.fillWidth: true
                    text: metaText
                    color: Theme.inkFaint
                    font.pixelSize: 9
                    elide: Text.ElideRight
                }
            }
        }

        MouseArea {
            id: rowMouse
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: trackRow.clicked()
        }
    }

    // A pulsing placeholder row that holds the tracks section's layout while
    // the request is in flight (or before it can even fire). Two of these
    // stand in for the typical "one to three tracks" case without changing
    // the popup's height when the real rows arrive.
    component CastTrackSkeleton: Item {
        width: parent ? parent.width : 0
        height: 36

        Row {
            anchors.left: parent.left
            anchors.leftMargin: 8
            anchors.right: parent.right
            anchors.rightMargin: 8
            anchors.verticalCenter: parent.verticalCenter
            spacing: 9

            Rectangle {
                width: 14; height: 14; radius: 7
                anchors.verticalCenter: parent.verticalCenter
                color: Qt.rgba(1, 1, 1, 0.05)

                SequentialAnimation on opacity {
                    loops: Animation.Infinite
                    running: true
                    NumberAnimation { from: 0.4; to: 0.85; duration: 900 }
                    NumberAnimation { from: 0.85; to: 0.4; duration: 900 }
                }
            }

            Column {
                anchors.verticalCenter: parent.verticalCenter
                spacing: 5

                Rectangle {
                    width: 100; height: 8; radius: 3
                    color: Qt.rgba(1, 1, 1, 0.05)

                    SequentialAnimation on opacity {
                        loops: Animation.Infinite
                        running: true
                        NumberAnimation { from: 0.4; to: 0.85; duration: 900 }
                        NumberAnimation { from: 0.85; to: 0.4; duration: 900 }
                    }
                }
                Rectangle {
                    width: 70; height: 6; radius: 3
                    color: Qt.rgba(1, 1, 1, 0.04)

                    SequentialAnimation on opacity {
                        loops: Animation.Infinite
                        running: true
                        NumberAnimation { from: 0.3; to: 0.7; duration: 900 }
                        NumberAnimation { from: 0.7; to: 0.3; duration: 900 }
                    }
                }
            }
        }
    }

    CastHelpPopup {
        id: castHelpPopup
        backend: bar.backend
    }

    function openCastHelp() {
        castHelpPopup.openFor(null)
    }

    function openCastHelpWithNetwork() {
        castHelpPopup.openFor({
            lanIp: bar.castLanIp,
            portStart: bar.castPort,
            portEnd: bar.castPort,
            testUrl: bar.castTestUrl,
            summary: bar.castHelpSummary,
            commands: bar.castHelpCommands
        })
    }

    readonly property bool chapterMenuOpen: chapterMenuPopup.visible
    readonly property bool castMenuOpen: castPopup.visible

    function closeChapterMenu() { chapterMenuPopup.close() }

    Connections {
        target: bar.player
        function onStateChanged() {
            bar.tick++
        }
        function onChapterListChanged() {
            bar.syncChapterList()
        }
    }

    Connections {
        target: bar.backend

        function onCastDevicesReady(json) {
            bar.castDiscovering = false
            try {
                bar.castDevices = JSON.parse(json) || []
            } catch (e) {
                bar.castDevices = []
                bar.castError = "Could not read the renderer list"
            }
        }

        function onCastDiscoveryFailed(message) {
            bar.castDiscovering = false
            bar.castDevices = []
            bar.castError = message
        }

        function onCastTracksReady(json) {
            bar.castTracksLoading = false
            bar.castTracksError = ""
            try {
                const tracks = JSON.parse(json) || {}
                bar.castAudioTracks = Array.isArray(tracks.audio)
                        ? tracks.audio : []
                bar.castSubtitleTracks = Array.isArray(tracks.subtitles)
                        ? tracks.subtitles : []
            } catch (e) {
                bar.castAudioTracks = []
                bar.castSubtitleTracks = []
                bar.castTracksError = "Could not read audio and subtitle tracks"
                return
            }
            bar.syncCastTrackSelection()
        }

        function onCastTracksFailed(message) {
            bar.castTracksLoading = false
            bar.castAudioTracks = []
            bar.castSubtitleTracks = []
            bar.castAudioId = "auto"
            bar.castSubtitleId = "auto"
            bar.castTracksError = message
            // Clear the loaded-for key so the retry button can re-request
            // against the same file. Without this the `castTracksLoadedFor`
            // guard would swallow the retry.
            bar.castTracksLoadedFor = ""
        }

        function onCastStarted(name) {
            bar.castBusy = false
            bar.castConnecting = false
            bar.castActive = true
            bar.castTracksLoading = false
            bar.castDeviceName = name
            bar.castError = ""
            bar.castWarning = ""
            bar.castReachable = false
            bar.castPaused = false
            castErrorClear.stop()
            bar.castPosition = bar.castStartPosition
            bar.castLastPosition = bar.castStartPosition
            bar.syncCastClock(bar.castStartPosition)
            // The renderer has the stream, so only one screen may play. Stop
            // libmpv (not pause) to release the GPU/audio device; the start
            // position is already on the renderer via `startCast`.
            if (bar.player) {
                bar.player.command(["stop"])
                bar.castLocalStopped = true
            }
            bar.triggerOSD("cast", "Casting to " + name)
        }

        function onCastNetworkReady(json) {
            try {
                const info = JSON.parse(json) || {}
                bar.castLanIp = info.lanIp || ""
                bar.castPort = info.port || 0
                bar.castTestUrl = info.testUrl || ""
                bar.castHelpSummary = info.help && info.help.summary
                        ? info.help.summary : ""
                bar.castHelpCommands = info.help && info.help.commands
                        ? info.help.commands : []
            } catch (e) {
                bar.castHelpCommands = []
            }
        }

        function onCastReachable() {
            bar.castReachable = true
            bar.castWarning = ""
        }

        function onCastUnreachable(json) {
            bar.castReachable = false
            bar.castWarning = "The renderer has not requested the stream yet."
            try {
                const info = JSON.parse(json) || {}
                bar.castLanIp = info.lanIp || bar.castLanIp
                bar.castPort = info.port || bar.castPort
                bar.castTestUrl = info.testUrl || bar.castTestUrl
                bar.castHelpSummary = info.help && info.help.summary
                        ? info.help.summary : bar.castHelpSummary
                bar.castHelpCommands = info.help && info.help.commands
                        ? info.help.commands : bar.castHelpCommands
            } catch (e) {}
        }

        function onCastFailed(message) {
            bar.castBusy = false
            bar.castDiscovering = false
            bar.castConnecting = false
            bar.castStatusPending = false
            bar.castError = message
        }

        function onCastStatusReady(json) {
            bar.castStatusPending = false
            try {
                const status = JSON.parse(json) || {}
                const stale = Date.now() < bar.castStatusGuardUntil
                if (!stale
                        && status.positionSecs !== undefined
                        && status.positionSecs !== null
                        && status.positionSecs >= 0) {
                    bar.syncCastClock(status.positionSecs)
                    if (status.positionSecs > 0 || bar.castLastPosition === 0)
                        bar.castLastPosition = status.positionSecs
                }
                if (status.durationSecs !== undefined
                        && status.durationSecs > 0)
                    bar.castDuration = status.durationSecs
                if (!stale)
                    bar.castPaused = status.paused === true
                bar.tickCastClock()
            } catch (e) {
                // A single malformed reply must not break the poll loop.
            }
        }

        function onCastControlFailed(message) {
            bar.castError = message
            bar.triggerOSD("cast", "Cast control failed")
            castErrorClear.restart()
        }

        function onCastStopped(positionSecs) {
            const resumeAt = (positionSecs > 0)
                            ? positionSecs
                            : (bar.castLastPosition > 0
                               ? bar.castLastPosition
                               : (positionSecs >= 0 ? positionSecs : 0))
            const shouldResume = bar.castResumeOnStop && bar.castLocalStopped
            const url = bar.playingUrl

            bar.castBusy = false
            bar.castActive = false
            bar.castConnecting = false
            bar.castDeviceName = ""
            bar.castPendingName = ""
            bar.castError = ""
            bar.castWarning = ""
            bar.castReachable = false
            bar.castTestUrl = ""
            bar.castHelpSummary = ""
            bar.castHelpCommands = []
            bar.castPaused = false
            bar.castDuration = 0
            bar.castPosition = 0
            bar.castLastPosition = 0
            bar.castVolumeSupported = true
            bar.castStatusPending = false
            bar.castDisplayPosition = 0
            bar.castClockAnchor = 0
            bar.castClockStartedAt = 0
            bar.castStatusGuardUntil = 0
            bar.castResumeOnStop = false
            bar.castLocalStopped = false
            castErrorClear.stop()

            if (shouldResume && bar.player !== null && url.length > 0) {
                // Hand the renderer's clock back to libmpv in one loadfile so
                // there is no visible black flash at 00:00 first.
                bar.player.command(["loadfile", url, "replace",
                                    "start=" + String(Math.max(0, resumeAt))])
                bar.triggerOSD("play", "Resumed at " + bar.fmt(resumeAt))
            } else {
                bar.triggerOSD("cast", "Cast stopped")
            }
        }
    }

    onPlayerChanged: if (bar.player) bar.syncChapterList()

    function syncChapterList() {
        if (!bar.player || bar.player.chapterList === undefined) {
            bar.chapterList = []
            return
        }
        var raw = bar.player.chapterList
        if (raw !== null && raw !== undefined && raw.length !== undefined) {
            var normalized = []
            for (var i = 0; i < raw.length; i++) {
                var ch = raw[i]
                if (ch && typeof ch === "object") {
                    normalized.push({
                        title: ch.title || ("Chapter " + (i + 1)),
                        time: ch.time || 0
                    })
                }
            }
            bar.chapterList = normalized
        } else {
            bar.chapterList = []
        }
    }

    function getChapterAtTime(t) {
        if (bar.chapterList && bar.chapterList.length > 0) {
            var currentTitle = ""
            for (var i = 0; i < bar.chapterList.length; i++) {
                var ch = bar.chapterList[i]
                if (ch && ch.time !== undefined && ch.time <= t) {
                    currentTitle = ch.title || ("Chapter " + (i + 1))
                } else if (ch && ch.time !== undefined && ch.time > t) {
                    break
                }
            }
            if (currentTitle.length > 0) return currentTitle
        }
        return ""
    }

    readonly property bool castViewActive: bar.castActive || bar.castConnecting

    function syncCastClock(seconds) {
        const value = Number(seconds)
        if (!isFinite(value)) return
        bar.castClockAnchor = Math.max(0, value)
        bar.castClockStartedAt = Date.now()
        bar.castDisplayPosition = bar.castClockAnchor
    }

    function tickCastClock() {
        if (!bar.castActive) {
            bar.castDisplayPosition = bar.castPosition
            return
        }
        if (bar.castPaused || bar.castConnecting) {
            bar.castDisplayPosition = bar.castPosition
            bar.castClockAnchor = bar.castPosition
            bar.castClockStartedAt = Date.now()
            return
        }
        if (bar.castClockStartedAt <= 0) {
            bar.syncCastClock(bar.castPosition)
            return
        }
        var next = bar.castClockAnchor
                 + (Date.now() - bar.castClockStartedAt) / 1000
        if (bar.castDuration > 0)
            next = Math.min(next, bar.castDuration)
        bar.castDisplayPosition = next
    }

    function pos() {
        if (bar.castViewActive) return bar.castDisplayPosition
        return bar.player !== null ? bar.player.position : 0
    }
    function dur() {
        if (bar.castViewActive) return bar.castDuration
        return bar.player !== null ? bar.player.duration : 0
    }
    function isPaused() {
        if (bar.castViewActive) return bar.castActive ? bar.castPaused : false
        return bar.player !== null ? bar.player.paused : true
    }
    function rate() { return bar.player !== null ? bar.player.speed : 1 }
    function vol() {
        if (bar.castViewActive) return bar.castVolume
        return bar.player !== null ? bar.player.volume : 100
    }
    function isMuted() {
        if (bar.castViewActive) return bar.castMuted
        return bar.player !== null ? bar.player.muted : false
    }

    function seekTo(seconds) {
        if (!isFinite(seconds)) return
        if (bar.castConnecting) return
        if (bar.castActive) {
            bar.castPosition = Math.max(0, seconds)
            bar.castLastPosition = bar.castPosition
            // A paused seek briefly resumes on renderers that stop playback
            // when Seek arrives while paused, so hide those status polls too.
            bar.castStatusGuardUntil = Date.now() + (bar.castPaused ? 4000 : 2500)
            bar.syncCastClock(bar.castPosition)
            if (bar.backend !== null) bar.backend.castSeek(bar.castPosition)
            return
        }
        if (bar.player !== null)
            bar.player.command(["seek", String(seconds), "absolute"])
    }

    function seekBy(seconds) {
        bar.seekTo(bar.pos() + seconds)
    }

    function toggleCastPlayback() {
        if (!bar.castActive || bar.backend === null) return
        if (bar.castPaused) {
            bar.castPaused = false
            bar.castStatusGuardUntil = Date.now() + 2500
            bar.syncCastClock(bar.castPosition)
            bar.backend.castPlay()
        } else {
            bar.castPaused = true
            bar.castStatusGuardUntil = Date.now() + 2500
            bar.castDisplayPosition = bar.castPosition
            bar.backend.castPause()
        }
    }

    function adjustCastVolume(delta) {
        if (!bar.castActive || !bar.castVolumeSupported
                || bar.backend === null) return
        const next = Math.max(0, Math.min(100, bar.castVolume + delta))
        bar.castVolume = next
        bar.backend.castSetVolume(next)
        bar.triggerOSD("volume", Math.round(next) + "%")
    }

    function currentFile() {
        if (!bar.files || bar.fileIdx < 0) return null
        for (var i = 0; i < bar.files.length; i++) {
            var file = bar.files[i]
            if (!file) continue
            if (file.idx === bar.fileIdx) return file
        }
        return bar.files[bar.fileIdx] || null
    }

    // --- Cast track helpers -------------------------------------------------

    function pickDefaultTrack(tracks) {
        if (!tracks || tracks.length === 0) return null
        for (var i = 0; i < tracks.length; i++) {
            if (tracks[i].isDefault === true) return tracks[i]
        }
        return tracks[0]
    }

    // Called whenever the track list changes (fresh load or a re-request).
    // Reconciles the current selection against the new list: keeps a valid
    // selection, otherwise picks the device default (or the first track).
    // "off" for subtitles is honoured and never auto-replaced.
    function syncCastTrackSelection() {
        // Audio
        var audioFound = false
        for (var i = 0; i < bar.castAudioTracks.length; i++) {
            if (bar.castAudioTracks[i].id === bar.castAudioId) {
                audioFound = true
                break
            }
        }
        if (!audioFound) {
            var defAudio = pickDefaultTrack(bar.castAudioTracks)
            bar.castAudioId = defAudio
                    ? defAudio.id
                    : (bar.castAudioTracks.length > 0
                       ? bar.castAudioTracks[0].id : "auto")
        }

        // Subtitles — "off" is a real user choice, don't override it
        if (bar.castSubtitleId !== "off") {
            var subFound = false
            for (var j = 0; j < bar.castSubtitleTracks.length; j++) {
                if (bar.castSubtitleTracks[j].id === bar.castSubtitleId) {
                    subFound = true
                    break
                }
            }
            if (!subFound) {
                var defSub = pickDefaultTrack(bar.castSubtitleTracks)
                bar.castSubtitleId = defSub
                        ? defSub.id
                        : (bar.castSubtitleTracks.length > 0
                           ? bar.castSubtitleTracks[0].id : "auto")
            }
        }
    }

    // User clicked an audio row. Applies the change live if a cast is up.
    // Backend needs `castSetAudioTrack(trackId)` — an invokable that tells
    // the renderer to switch. If the method isn't exposed (older backend),
    // the selection still updates locally so a subsequent startCast sends
    // the right track.
    function selectCastAudio(id) {
        if (bar.castAudioId === id) return
        bar.castAudioId = id
        if (bar.castActive && bar.backend !== null
                && typeof bar.backend.castSetAudioTrack === "function") {
            bar.backend.castSetAudioTrack(id)
        }
    }

    // User clicked a subtitle row (or "Off"). Same live-apply rule.
    function selectCastSubtitle(id) {
        if (bar.castSubtitleId === id) return
        bar.castSubtitleId = id
        if (bar.castActive && bar.backend !== null
                && typeof bar.backend.castSetSubtitleTrack === "function") {
            bar.backend.castSetSubtitleTrack(id)
        }
    }

    function openCastMenu() {
        if (bar.torrentId < 0 || bar.backend === null) return
        bar.castError = ""
        bar.castWarning = ""
        // Position the popup BEFORE opening so it doesn't briefly flash at
        // (0, 0) while the polling timer catches up on the first tick.
        castPopup.refreshBtnPos()
        castPopup.open()
        // Always try to load tracks — loadCastTracks itself guards on the
        // file being ready and is idempotent for the same file.
        bar.loadCastTracks()
        if (!bar.castActive && !bar.castBusy && !bar.castDiscovering) {
            bar.discoverCasts()
        }
    }

    function loadCastTracks() {
        if (bar.backend === null || bar.torrentId < 0 || bar.fileIdx < 0) return
        // Skip if we already have tracks for this file and the last request
        // succeeded. This stops the popup from flickering to skeletons on
        // every open/close cycle for the same episode.
        const key = String(bar.torrentId) + ":" + String(bar.fileIdx)
        if (bar.castTracksLoadedFor === key
                && bar.castTracksError.length === 0
                && bar.castTracksRequested) {
            return
        }
        bar.castTracksLoadedFor = key
        bar.castTracksRequested = true
        bar.castTracksLoading = true
        bar.castTracksError = ""
        bar.castAudioTracks = []
        bar.castSubtitleTracks = []
        const file = bar.currentFile()
        const filename = file && file.name ? file.name : ""
        bar.backend.getCastTracks(JSON.stringify({
            torrentId: bar.torrentId,
            fileIdx: bar.fileIdx,
            filename: filename
        }))
    }

    function discoverCasts() {
        if (bar.backend === null) return
        bar.castDiscovering = true
        bar.castBusy = false
        bar.castDevices = []
        bar.castError = ""
        bar.backend.discoverCastDevices()
    }

    function startCast(location, name) {
        if (bar.backend === null || location.length === 0) return
        bar.castPendingName = (name !== undefined && String(name).length > 0)
                            ? String(name) : ""
        const file = bar.currentFile()
        const filename = file && file.name ? file.name : "Kitsune stream"
        const title = filename
        const size = file && file.lengthBytes ? file.lengthBytes : 0
        const rawDuration = bar.dur()
        const duration = isFinite(rawDuration) && rawDuration > 0
                       ? Math.round(rawDuration) : 0
        const rawPosition = bar.pos()
        const startPosition = isFinite(rawPosition) && rawPosition > 0
                            ? Math.floor(rawPosition) : 0
        bar.castBusy = true
        bar.castConnecting = true
        bar.castDiscovering = false
        bar.castError = ""
        bar.castWarning = ""
        bar.castReachable = false
        bar.castDeviceName = bar.castPendingName
        bar.castStartPosition = startPosition
        bar.castLastPosition = startPosition
        bar.castPosition = startPosition
        bar.castDuration = duration
        bar.castPaused = false
        bar.castVolumeSupported = true
        bar.castLocalStopped = false
        bar.castResumeOnStop = false
        bar.castStatusGuardUntil = 0
        bar.syncCastClock(startPosition)
        bar.backend.startCast(JSON.stringify({
            location: location,
            torrentId: bar.torrentId,
            fileIdx: bar.fileIdx,
            title: title,
            filename: filename,
            durationSecs: duration,
            sizeBytes: size,
            startPositionSecs: startPosition,
            subtitleTrack: bar.castSubtitleId,
            audioTrack: bar.castAudioId
        }))
    }

    function startManualCast() {
        const location = bar.castManualLocation.trim()
        if (location.length === 0) return
        bar.startCast(location)
    }

    function stopCast(resume) {
        if (bar.backend === null
                || (!bar.castActive && !bar.castBusy && !bar.castConnecting))
            return
        bar.castResumeOnStop = resume !== false
        bar.castBusy = true
        bar.castError = ""
        bar.castWarning = ""
        bar.backend.stopCast()
    }

    function fmt(seconds) {
        if (!seconds || seconds <= 0 || !isFinite(seconds)) return "00:00"
        const s = Math.floor(seconds % 60)
        const m = Math.floor((seconds / 60) % 60)
        const h = Math.floor(seconds / 3600)
        const ss = s < 10 ? "0" + s : "" + s
        const mm = m < 10 ? "0" + m : "" + m
        if (h > 0) return h + ":" + mm + ":" + ss
        return mm + ":" + ss
    }

    // The mpv cache window, exactly as `seekable-ranges` reports it: the
    // spans the demuxer can serve right now, clamped into [0, duration] with
    // gaps of 2.5s or less bridged (the prototype's `coalesceSpans`
    // coalescing -- hairline gaps would render as flickering dashes).
    // Deliberately NOT a "cached so far" fill: this is a MOVING window around
    // the playhead. mpv keeps a ~30s read-ahead and a 16MiB back buffer, so
    // the back edge slides forward as old data is evicted, the leading edge
    // grows while the torrent feeds the demuxer, and the whole stripe travels
    // with playback -- the way mpv's own cache display moves. The backend
    // only re-emits `seekableRanges` when a range actually changes.
    function cachedSpans() {
        if (!bar.player || bar.player.seekableRanges === undefined) return []
        const raw = bar.player.seekableRanges
        if (!raw || raw.length === undefined) return []
        const dur = bar.dur()
        if (!dur || dur <= 0) return []
        const list = []
        for (let i = 0; i < raw.length; i++) {
            const a = Math.max(0, raw[i].start)
            const z = Math.min(dur, raw[i].end)
            if (z > a) list.push([a, z])
        }
        list.sort((x, y) => x[0] - y[0])
        const out = []
        for (let i = 0; i < list.length; i++) {
            const last = out.length > 0 ? out[out.length - 1] : null
            if (last && list[i][0] - last.end <= 2.5) {
                last.end = Math.max(last.end, list[i][1])
            } else {
                out.push({ start: list[i][0], end: list[i][1] })
            }
        }
        return out
    }

    // Remaining cache ahead of the playhead, in media seconds. This is mpv's
    // `cache-duration` (the `cacheAhead` property, polled at 200ms; the
    // backend reads it from `demuxer-cache-state` and falls back to
    // `demuxer-cache-time` minus the playhead, because that property alone is
    // the buffered-end TIMESTAMP, not a duration): it GROWS while the torrent
    // delivers data faster than the decoder consumes it, SHRINKS as the
    // playhead advances, and jumps back up on a backward seek inside a cached
    // span. Never a cumulative total -- exactly the "how long can I keep
    // watching before it stalls" number.
    function cacheAheadSeconds() {
        if (!bar.player || bar.player.cacheAhead === undefined) return 0
        return Math.max(0, bar.player.cacheAhead)
    }

    // "57s" / "2m 20s", the shape mpv's own OSC and the web player use.
    function fmtCacheAhead(s) {
        s = Math.max(0, Math.round(s))
        if (s < 60) return s + "s"
        const r = s % 60
        return Math.floor(s / 60) + "m " + (r < 10 ? "0" + r : "" + r) + "s"
    }

    // Health tint for the cache dot: how safely playback can continue if the
    // swarm dropped this instant. Green >= 45s, amber >= 12s, red below.
    function cacheHealthColor(s) {
        if (s < 12) return Theme.healthRed
        if (s < 45) return Theme.healthYellow
        return Theme.healthGreen
    }

    // Bytes as whole MiB, for the RAM buffer chip.
    function fmtMib(bytes) {
        return String(Math.round((bytes || 0) / (1024 * 1024)))
    }

    // Bytes in the largest unit that keeps the number readable (MB/GB...),
    // for the "cached X / Y" chip: a 1.3 GiB episode in MiB would read
    // "1288 / 1360" and hide the point.
    function fmtBytes(bytes) {
        if (!bytes || bytes <= 0) return "0 B"
        const units = ["B", "KB", "MB", "GB", "TB"]
        let v = bytes, u = 0
        while (v >= 1024 && u < units.length - 1) { v /= 1024; u++ }
        return v.toFixed(v < 10 && u > 0 ? 1 : 0) + " " + units[u]
    }

    // The playing file's downloaded/total bytes, for classic (disk)
    // streaming: how much of the episode is actually on the drive. Null when
    // anything is missing -- RAM streaming (the buffer chip covers it), a
    // local file (no torrent), or a file whose total is not known yet.
    function cachedInfo() {
        if (bar.torrentStats === null || bar.fileIdx < 0) return null
        if (!(bar.files && bar.files.length > 0)) return null
        if (bar.torrentId >= 0 && bar.backend
                && bar.backend.isRamStreaming(bar.torrentId)) return null
        const per = bar.torrentStats.fileProgress
        if (!per || per.length <= bar.fileIdx) return null
        let total = 0
        for (let i = 0; i < bar.files.length; i++) {
            if (bar.files[i] && bar.files[i].idx === bar.fileIdx)
                total = bar.files[i].lengthBytes
        }
        if (total <= 0) return null
        return { done: per[bar.fileIdx] || 0, total: total }
    }

    // On-disk download coverage for classic (disk) streaming, as a span the
    // same shape the demuxer stripe consumes: from the START of the episode
    // to how much has been downloaded. The engine reports done bytes per
    // file and the timeline runs in seconds, so the byte fraction doubles as
    // the time fraction -- within one episode the bitrate is close enough to
    // uniform for the stripe to track reality. Null (and no stripe) for RAM
    // streaming (its chip + window stripe tell that story), local files
    // (everything is on disk already) and unknown totals.
    function diskSpans() {
        const info = bar.cachedInfo()
        const d = bar.dur()
        if (!info || d <= 0) return []
        const frac = Math.min(1, info.done / info.total)
        if (frac <= 0) return []
        return [{ start: 0, end: frac * d }]
    }

    // Download rate in MiB/s (the engine's per-torrent rate; the backend
    // converts already). "—" while nothing is arriving: paused, stalled,
    // or still handshaking with the swarm.
    function speedLabel() {
        if (bar.torrentStats === null) return ""
        const mbps = bar.torrentStats.downloadMbps || 0
        if (mbps <= 0) return "\u2014"
        return mbps.toFixed(1) + " MiB/s"
    }

    // Peers currently transferring pieces. "…" while the swarm is still
    // connecting, "0" once the trackers have answered and found nobody.
    function peersLabel() {
        if (bar.torrentStats === null) return ""
        const live = bar.torrentStats.peersLive || 0
        if (live > 0) return String(live)
        const warming = (bar.torrentStats.peersConnecting || 0)
            + (bar.torrentStats.peersQueued || 0)
        return warming > 0 ? "\u2026" : "0"
    }

    // Track pieces grow while the pointer works the bar, so the played layer
    // is easier to judge before committing to a seek.
    readonly property real trackHeight: (seek.hovering || seek.dragging) ? 7 : 4
    // The cache stripe color: the prototype's `cacheStripe` token. A near
    // black line through the track -- the mpv look -- that stays readable on
    // both the dark glass track and the light one.
    readonly property color cacheStripe: Qt.rgba(0, 0, 0, 0.82)
    // The on-disk coverage stripe: a dim white fill, YouTube's buffered-bar
    // vocabulary -- "this is on the drive" -- so it reads underneath the
    // black mpv cache stripe instead of fighting it for attention.
    readonly property color diskStripe: Qt.rgba(1, 1, 1, 0.26)
    // The stripe runs thinner than the track it sits in: 3px inside the
    // grown (7px) hovered track, 2px inside the idle (4px) one, exactly like
    // the prototype's seek row.
    readonly property real stripeHeight: trackHeight > 4 ? 3 : 2

    function formattedTimeDisplay() {
        const currentPos = bar.pos()
        const totalDur = bar.dur()
        if (bar.showRemainingTime) {
            const remaining = Math.max(0, totalDur - currentPos)
            return "-" + bar.fmt(remaining)
        }
        return bar.fmt(currentPos)
    }

    function volReadout() {
        if (bar.castActive && !bar.castVolumeSupported) return "\u2014"
        if (bar.isMuted()) return "Muted"
        return Math.round(bar.vol()) + "%"
    }

    // The bar owns the pointer: clicks and the wheel must not fall through to
    // the video underneath (click-to-pause, wheel-volume). The wheel seeks
    // here instead, except over the volume pill.
    MouseArea {
        anchors.fill: parent
        acceptedButtons: Qt.AllButtons
        onWheel: function (wheel) {
            wheel.accepted = true
            if (!bar.player && !bar.castActive) return
            if (!bar.timelineOnly) {
                const p = volControl.mapFromItem(bar, wheel.x, wheel.y)
                if (p.x >= 0 && p.x <= volControl.width
                        && p.y >= 0 && p.y <= volControl.height)
                    return
            }
            const notches = wheel.angleDelta.y / 120
            if (notches === 0) return
            const step = notches * 5
            bar.seekBy(step)
            bar.triggerOSD(step > 0 ? "forward" : "rewind",
                           (step > 0 ? "+" : "") + Math.round(step) + "s")
        }
    }

    GlassPanel {
        anchors.fill: parent
        radius: 14
        strong: true

        ColumnLayout {
            anchors.fill: parent
            anchors.margins: 8
            spacing: 6

            // --- Timeline Seek Bar & Floating Time Badges ------------------
            RowLayout {
                Layout.fillWidth: true
                spacing: 8

                // Current / Remaining Position Timestamp on Timeline
                Text {
                    text: bar.formattedTimeDisplay()
                    color: Theme.accent
                    font.pixelSize: 11
                    font.family: "monospace"
                    font.bold: true

                    ToolTip.visible: timeHover.containsMouse
                    ToolTip.text: bar.showRemainingTime
                                  ? "Click to show elapsed time"
                                  : "Click to show remaining time"
                    ToolTip.delay: 300

                    MouseArea {
                        id: timeHover
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: bar.showRemainingTime = !bar.showRemainingTime
                    }
                }

                // Seek Track Area
                Item {
                    id: seek
                    Layout.fillWidth: true
                    height: 18

                    property bool dragging: false
                    property bool hovering: false
                    property real hoverFraction: 0
                    property real dragFraction: 0

                    readonly property real hoverTime: (seek.dragging
                        ? seek.dragFraction : seek.hoverFraction) * bar.dur()
                    readonly property real fraction: {
                        if (seek.dragging) return seek.dragFraction
                        const d = bar.dur()
                        if (d <= 0) return 0
                        return Math.min(Math.max(bar.pos() / d, 0), 1)
                    }

                    // Floating Video Preview & Section Title Tooltip Card
                    Rectangle {
                        id: hoverTooltip
                        visible: (seek.hovering || seek.dragging) && bar.dur() > 0
                                 && !bar.castActive
                        z: 30
                        x: Math.min(Math.max(0, (seek.width * (seek.dragging
                            ? seek.dragFraction : seek.hoverFraction)) - width / 2),
                            seek.width - width)
                        anchors.bottom: seek.top
                        anchors.bottomMargin: 8
                        width: 160
                        height: 118
                        radius: 10
                        color: Qt.rgba(0.07, 0.07, 0.11, 0.95)
                        border.width: 1
                        border.color: Theme.glassBorder
                        clip: true

                        readonly property string chapTitle:
                            bar.getChapterAtTime(seek.hoverTime)

                        ColumnLayout {
                            anchors.fill: parent
                            anchors.margins: 4
                            spacing: 4

                            Rectangle {
                                Layout.fillWidth: true
                                Layout.preferredHeight: 88
                                radius: 6
                                color: "black"
                                clip: true

                                MpvObject {
                                    id: previewPlayer
                                    anchors.fill: parent
                                    visible: (seek.hovering || seek.dragging)
                                             && bar.dur() > 0

                                    function setupPreview() {
                                        // RAM streams never feed the preview:
                                        // the frame candy is not worth 32 MiB
                                        // of buffer churn per hover position.
                                        if (bar.backend && bar.torrentId >= 0
                                                && bar.backend.isRamStreaming(
                                                    bar.torrentId))
                                            return
                                        setProperty("pause", true)
                                        setProperty("mute", true)
                                        setProperty("aid", "no")
                                        setProperty("sid", "no")
                                        if (renderReady
                                                && bar.playingUrl.length > 0)
                                            command(["loadfile", bar.playingUrl,
                                                     "replace"])
                                    }

                                    Component.onCompleted: setupPreview()
                                    onRenderReadyChanged:
                                        if (renderReady) setupPreview()
                                }

                                Connections {
                                    target: bar
                                    function onPlayingUrlChanged() {
                                        if (bar.backend && bar.torrentId >= 0
                                                && bar.backend.isRamStreaming(
                                                    bar.torrentId))
                                            return
                                        if (previewPlayer
                                                && previewPlayer.renderReady
                                                && bar.playingUrl.length > 0)
                                            previewPlayer.command(["loadfile",
                                                bar.playingUrl, "replace"])
                                    }
                                }

                                // A REPEATING throttle, not a one-shot debounce.
                                Timer {
                                    id: previewSeekTimer
                                    interval: 120
                                    repeat: true
                                    running: (seek.hovering || seek.dragging)
                                             && bar.dur() > 0
                                    onTriggered: {
                                        if (previewPlayer && bar.dur() > 0)
                                            previewPlayer.command(["seek",
                                                String(seek.hoverTime),
                                                "absolute+keyframes"])
                                    }
                                }

                                Connections {
                                    target: seek
                                    function onHoveringChanged() {
                                        if (seek.hovering && previewPlayer
                                                && bar.dur() > 0)
                                            previewPlayer.command(["seek",
                                                String(seek.hoverTime),
                                                "absolute+keyframes"])
                                    }
                                }
                            }

                            RowLayout {
                                Layout.fillWidth: true
                                Layout.preferredHeight: 18
                                Layout.leftMargin: 4
                                Layout.rightMargin: 4
                                spacing: 4

                                Text {
                                    Layout.fillWidth: true
                                    text: hoverTooltip.chapTitle.length > 0
                                          ? hoverTooltip.chapTitle : "Episode"
                                    color: Theme.accent
                                    font.pixelSize: 10
                                    font.bold: true
                                    elide: Text.ElideRight
                                }

                                Text {
                                    text: bar.fmt(seek.hoverTime)
                                    color: Theme.ink
                                    font.pixelSize: 10
                                    font.bold: true
                                    font.family: "monospace"
                                }
                            }
                        }
                    }

                    // Background Track
                    Rectangle {
                        anchors.verticalCenter: parent.verticalCenter
                        width: parent.width
                        height: bar.trackHeight
                        radius: height / 2
                        color: Theme.glassFillHover
                    }

                    // On-disk coverage -- classic (disk) streaming only.
                    Repeater {
                        model: bar.diskSpans()

                        delegate: Rectangle {
                            required property var modelData

                            visible: bar.dur() > 0
                                     && modelData.end > modelData.start
                            anchors.verticalCenter: parent.verticalCenter
                            x: (modelData.start / bar.dur()) * seek.width
                            width: ((Math.min(modelData.end, bar.dur())
                                     - Math.min(modelData.start, bar.dur()))
                                    / bar.dur()) * seek.width
                            height: bar.stripeHeight
                            radius: height / 2
                            color: bar.diskStripe
                        }
                    }

                    // Played Progress
                    Rectangle {
                        anchors.verticalCenter: parent.verticalCenter
                        width: parent.width * seek.fraction
                        height: bar.trackHeight
                        radius: height / 2
                        gradient: Gradient {
                            orientation: Gradient.Horizontal
                            GradientStop { position: 0.0; color: Theme.accent }
                            GradientStop { position: 1.0; color: Theme.accentHover }
                        }
                    }

                    // Cached ranges -- the black cache bar from the prototype,
                    // the mpv look.
                    Repeater {
                        model: bar.cachedSpans()

                        delegate: Rectangle {
                            required property var modelData

                            visible: bar.dur() > 0
                                     && modelData.end > modelData.start
                            anchors.verticalCenter: parent.verticalCenter
                            x: (modelData.start / bar.dur()) * seek.width
                            width: Math.max(2,
                                ((Math.min(modelData.end, bar.dur())
                                  - Math.min(modelData.start, bar.dur()))
                                 / bar.dur()) * seek.width)
                            height: bar.stripeHeight
                            radius: height / 2
                            color: bar.cacheStripe
                        }
                    }

                    // Embedded Chapter Markers
                    Repeater {
                        model: bar.chapterList
                        delegate: Rectangle {
                            required property var modelData
                            readonly property real chTime: modelData.time || 0
                            visible: bar.dur() > 0 && chTime > 0
                                     && chTime < bar.dur()
                            x: (chTime / bar.dur()) * seek.width - 1
                            anchors.verticalCenter: parent.verticalCenter
                            width: 2
                            height: 6
                            radius: 1
                            color: Theme.inkFaint
                            z: 5
                        }
                    }

                    // Scrubber Knob
                    Rectangle {
                        visible: bar.dur() > 0
                        x: Math.min(parent.width - width,
                                    Math.max(0, parent.width * seek.fraction
                                                - width / 2))
                        anchors.verticalCenter: parent.verticalCenter
                        width: 12
                        height: 12
                        radius: 6
                        color: Theme.accent
                        border.width: 2
                        border.color: Theme.surfaceRaised
                        z: 10
                    }

                    MouseArea {
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onEntered: seek.hovering = true
                        onExited: seek.hovering = false
                        onPositionChanged: function (mouse) {
                            seek.hoverFraction = Math.min(Math.max(
                                mouse.x / width, 0), 1)
                            if (seek.dragging) {
                                seek.dragFraction = seek.hoverFraction
                            }
                        }
                        onPressed: function (mouse) {
                            seek.dragging = true
                            seek.hoverFraction = Math.min(Math.max(
                                mouse.x / width, 0), 1)
                            seek.dragFraction = seek.hoverFraction
                        }
                        onReleased: {
                            seek.dragging = false
                            const d = bar.dur()
                            if (d > 0) bar.seekTo(seek.dragFraction * d)
                        }
                    }
                }

                // Total Duration Timestamp on Timeline
                Text {
                    text: bar.fmt(bar.dur())
                    color: Theme.inkMuted
                    font.pixelSize: 11
                    font.family: "monospace"
                    font.bold: true
                }

                // ---- live transfer chips (torrent streaming only) ----------

                Rectangle {
                    visible: bar.torrentStats !== null && bar.dur() > 0
                    implicitWidth: cacheChipRow.implicitWidth + 14
                    height: 22
                    radius: 11
                    color: Theme.glassFillHover
                    border.width: 1
                    border.color: Theme.glassBorder

                    Row {
                        id: cacheChipRow
                        anchors.centerIn: parent
                        spacing: 6

                        Rectangle {
                            width: 6; height: 6; radius: 3
                            anchors.verticalCenter: parent.verticalCenter
                            color: bar.cacheHealthColor(bar.cacheAheadSeconds())
                        }
                        Text {
                            anchors.verticalCenter: parent.verticalCenter
                            text: "Cache " + bar.fmtCacheAhead(
                                bar.cacheAheadSeconds())
                            color: Theme.ink
                            font.pixelSize: 10
                            font.bold: true
                        }
                    }
                }

                Rectangle {
                    visible: bar.torrentStats !== null
                             && bar.torrentStats.ramBuffer !== undefined
                             && bar.torrentStats.ramBuffer !== null
                    implicitWidth: ramChipRow.implicitWidth + 14
                    height: 22
                    radius: 11
                    color: Theme.glassFillHover
                    border.width: 1
                    border.color: Theme.glassBorder

                    Row {
                        id: ramChipRow
                        anchors.centerIn: parent
                        spacing: 6

                        Rectangle {
                            width: 6; height: 6; radius: 3
                            anchors.verticalCenter: parent.verticalCenter
                            color: (bar.torrentStats !== null
                                    && bar.torrentStats.ramBuffer
                                    && bar.torrentStats.ramBuffer.ghostReads > 0)
                                   ? Theme.healthYellow
                                   : Theme.healthGreen
                        }
                        Text {
                            anchors.verticalCenter: parent.verticalCenter
                            text: {
                                if (!bar.torrentStats || !bar.torrentStats.ramBuffer)
                                    return ""
                                const rb = bar.torrentStats.ramBuffer
                                return "Buffer " + bar.fmtMib(rb.storedBytes)
                                    + " / " + bar.fmtMib(rb.limitBytes) + " MiB"
                            }
                            color: Theme.ink
                            font.pixelSize: 10
                            font.bold: true
                        }
                    }
                }

                Rectangle {
                    readonly property var info: bar.cachedInfo()
                    visible: info !== null
                    implicitWidth: cachedChipRow.implicitWidth + 14
                    height: 22
                    radius: 11
                    color: Theme.glassFillHover
                    border.width: 1
                    border.color: Theme.glassBorder

                    Row {
                        id: cachedChipRow
                        anchors.centerIn: parent
                        spacing: 5

                        Text {
                            anchors.verticalCenter: parent.verticalCenter
                            text: "\u2935"
                            color: Theme.inkMuted
                            font.pixelSize: 11
                            font.bold: true
                        }
                        Text {
                            anchors.verticalCenter: parent.verticalCenter
                            text: {
                                const info = cachedChipRow.parent.info
                                if (info === null) return ""
                                return bar.fmtBytes(info.done) + " / "
                                    + bar.fmtBytes(info.total)
                            }
                            color: Theme.ink
                            font.pixelSize: 10
                            font.bold: true
                        }
                    }
                }

                Rectangle {
                    visible: bar.torrentStats !== null
                    implicitWidth: speedChipRow.implicitWidth + 14
                    height: 22
                    radius: 11
                    color: Theme.glassFillHover
                    border.width: 1
                    border.color: Theme.glassBorder

                    Row {
                        id: speedChipRow
                        anchors.centerIn: parent
                        spacing: 5

                        Text {
                            anchors.verticalCenter: parent.verticalCenter
                            text: "\u2193"
                            color: Theme.inkMuted
                            font.pixelSize: 11
                            font.bold: true
                        }
                        Text {
                            anchors.verticalCenter: parent.verticalCenter
                            text: bar.speedLabel()
                            color: Theme.ink
                            font.pixelSize: 10
                            font.bold: true
                        }
                    }
                }

                Rectangle {
                    visible: bar.torrentStats !== null
                    implicitWidth: peersChipRow.implicitWidth + 14
                    height: 22
                    radius: 11
                    color: Theme.glassFillHover
                    border.width: 1
                    border.color: Theme.glassBorder

                    Row {
                        id: peersChipRow
                        anchors.centerIn: parent
                        spacing: 5

                        Text {
                            anchors.verticalCenter: parent.verticalCenter
                            text: bar.peersLabel()
                            color: Theme.ink
                            font.pixelSize: 10
                            font.bold: true
                        }
                        Text {
                            anchors.verticalCenter: parent.verticalCenter
                            text: "peers"
                            color: Theme.inkMuted
                            font.pixelSize: 10
                        }
                    }
                }
            }

            // --- Controls Action Row -------------------------------
            RowLayout {
                Layout.fillWidth: true
                spacing: 6
                visible: !bar.timelineOnly

                Rectangle {
                    width: 32
                    height: 32
                    radius: 10
                    color: playMouse.containsMouse
                           ? Theme.accentHover : Theme.accent

                    PlayerIcon {
                        anchors.centerIn: parent
                        kind: bar.isPaused() ? "play" : "pause"
                        color: "white"
                        width: 14
                        height: 14
                    }

                    MouseArea {
                        id: playMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: {
                            if (bar.castActive) {
                                bar.toggleCastPlayback()
                            } else if (!bar.castConnecting && bar.player) {
                                bar.player.command(["cycle", "pause"])
                            }
                        }
                    }
                }

                Rectangle {
                    height: 32
                    radius: 10
                    color: Theme.glassFillSubtle
                    border.width: 1
                    border.color: Theme.glassBorder
                    implicitWidth: pillRow.implicitWidth + 8

                    Row {
                        id: pillRow
                        anchors.centerIn: parent
                        spacing: 2

                        PillButton {
                            icon: "rewind"
                            tip: "Jump back 5s"
                            onClicked: {
                                bar.seekBy(-5)
                                bar.triggerOSD("rewind", "-5s")
                            }
                        }
                        PillButton {
                            icon: "prev"
                            tip: "Previous frame"
                            visible: !bar.castActive
                            onClicked: {
                                if (bar.player) bar.player.command(["frame-back-step"])
                                bar.triggerOSD("prev", "Step Back")
                            }
                        }
                        PillButton {
                            icon: "next"
                            tip: "Next frame"
                            visible: !bar.castActive
                            onClicked: {
                                if (bar.player) bar.player.command(["frame-step"])
                                bar.triggerOSD("next", "Step Forward")
                            }
                        }
                        PillButton {
                            icon: "forward"
                            tip: "Jump forward 5s"
                            onClicked: {
                                bar.seekBy(5)
                                bar.triggerOSD("forward", "+5s")
                            }
                        }
                    }
                }

                Rectangle {
                    visible: bar.chapterList.length > 0 && !bar.castActive
                    height: 32
                    radius: 10
                    color: Theme.glassFillSubtle
                    border.width: 1
                    border.color: Theme.glassBorder
                    implicitWidth: chapNavRow.implicitWidth + 8

                    Row {
                        id: chapNavRow
                        anchors.centerIn: parent
                        spacing: 2

                        PillButton {
                            icon: "rewind"
                            tip: "Previous chapter"
                            onClicked: {
                                if (bar.player) {
                                    bar.player.command(["add", "chapter", "-1"])
                                    bar.triggerOSD("rewind", "Previous Chapter")
                                }
                            }
                        }
                        PillButton {
                            icon: "forward"
                            tip: "Next chapter"
                            onClicked: {
                                if (bar.player) {
                                    bar.player.command(["add", "chapter", "1"])
                                    bar.triggerOSD("forward", "Next Chapter")
                                }
                            }
                        }
                    }
                }

                Rectangle {
                    visible: !bar.castActive
                    height: 32
                    radius: 10
                    color: Theme.glassFillSubtle
                    border.width: 1
                    border.color: Theme.glassBorder
                    implicitWidth: skipRow.implicitWidth + 12

                    RowLayout {
                        id: skipRow
                        anchors.centerIn: parent
                        spacing: 4

                        TextPillButton {
                            label: "Skip OP"
                            tip: "Skip Opening"
                            onClicked: bar.skipIntro()
                        }

                        TextPillButton {
                            label: "Skip ED"
                            tip: "Skip Ending"
                            onClicked: bar.skipEnding()
                        }
                    }
                }

                // Layout Spacer (pushes right-hand buttons to the right side)
                Item {
                    Layout.fillWidth: true
                }

                Rectangle {
                    visible: bar.chapterList.length > 0 && !bar.castActive
                    id: chapterMenuBtn
                    height: 32
                    radius: 8
                    color: chapterMenuMouse.containsMouse
                           ? Theme.glassFillHover : Theme.glassFillSubtle
                    border.width: 1
                    border.color: chapterMenuPopup.visible
                                  ? Theme.accent : Theme.glassBorder
                    implicitWidth: Math.max(110, chapterMenuLabel.implicitWidth + 24)

                    readonly property string currentTitle: {
                        if (bar.chapterList.length === 0) return ""
                        const p = bar.pos()
                        var title = bar.chapterList[0].title
                        for (var i = 0; i < bar.chapterList.length; i++) {
                            if (bar.chapterList[i].time <= p)
                                title = bar.chapterList[i].title
                            else break
                        }
                        return title
                    }

                    RowLayout {
                        anchors.centerIn: parent
                        spacing: 4
                        Text {
                            id: chapterMenuLabel
                            text: chapterMenuBtn.currentTitle || "Chapters"
                            color: Theme.ink
                            font.pixelSize: 10
                            font.bold: true
                            elide: Text.ElideRight
                            Layout.maximumWidth: 120
                        }
                        Text {
                            text: "▾"
                            color: Theme.inkMuted
                            font.pixelSize: 9
                        }
                    }

                    MouseArea {
                        id: chapterMenuMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: {
                            if (chapterMenuPopup.visible) chapterMenuPopup.close()
                            else chapterMenuPopup.open()
                        }
                    }

                    Popup {
                        id: chapterMenuPopup
                        y: -height - 6
                        readonly property real btnLeftInBar:
                            chapterMenuBtn.mapToItem(bar, 0, 0).x
                        x: Math.min(0, (bar.width - 8) - btnLeftInBar - width)
                        width: Math.max(220, chapterMenuBtn.width)
                        height: Math.min(320, chapMenuColumn.implicitHeight + 16)
                        modal: false
                        focus: true
                        closePolicy: Popup.CloseOnEscape
                        background: Rectangle {
                            radius: 10
                            color: Theme.surfaceRaised
                            border.width: 1
                            border.color: Theme.borderSubtle
                        }
                        padding: 8

                        Flickable {
                            anchors.fill: parent
                            contentHeight: chapMenuColumn.implicitHeight
                            clip: true
                            ScrollBar.vertical: ScrollBar {
                                policy: ScrollBar.AsNeeded
                            }

                            Column {
                                id: chapMenuColumn
                                width: parent.width
                                spacing: 2

                                Repeater {
                                    model: bar.chapterList
                                    delegate: Rectangle {
                                        required property var modelData
                                        required property int index
                                        width: chapMenuColumn.width
                                        height: 28
                                        radius: 6
                                        color: chapRowMouse.containsMouse
                                               ? Theme.glassFillHover
                                               : "transparent"

                                        RowLayout {
                                            anchors.fill: parent
                                            anchors.leftMargin: 8
                                            anchors.rightMargin: 8
                                            spacing: 8
                                            Text {
                                                text: bar.fmt(modelData.time)
                                                color: Theme.accent
                                                font.pixelSize: 10
                                                font.bold: true
                                                font.family: "monospace"
                                                Layout.preferredWidth: 48
                                            }
                                            Text {
                                                text: modelData.title
                                                color: Theme.ink
                                                font.pixelSize: 10
                                                elide: Text.ElideRight
                                                Layout.fillWidth: true
                                            }
                                        }

                                        MouseArea {
                                            id: chapRowMouse
                                            anchors.fill: parent
                                            hoverEnabled: true
                                            cursorShape: Qt.PointingHandCursor
                                            onClicked: {
                                                if (bar.player) {
                                                    bar.player.setProperty(
                                                        "chapter", index)
                                                    bar.triggerOSD("forward",
                                                        modelData.title)
                                                }
                                                chapterMenuPopup.close()
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                Rectangle {
                    id: stopCastControl
                    visible: bar.castActive || bar.castConnecting
                    height: 32
                    radius: 10
                    color: stopCastMouse.containsMouse
                           ? Qt.rgba(0.78, 0.24, 0.30, 0.22)
                           : Theme.glassFillSubtle
                    border.width: 1
                    border.color: stopCastMouse.containsMouse
                                  ? Theme.healthRed : Theme.glassBorder
                    implicitWidth: stopCastLabel.implicitWidth + 20

                    Text {
                        id: stopCastLabel
                        anchors.centerIn: parent
                        text: bar.castConnecting ? "Cancel Casting"
                                                 : "Stop Casting"
                        color: stopCastMouse.containsMouse
                               ? Theme.healthRed : Theme.inkMuted
                        font.pixelSize: 10
                        font.bold: true
                    }

                    MouseArea {
                        id: stopCastMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: bar.stopCast()
                    }
                }

                Rectangle {
                    id: volControl
                    height: 32
                    radius: 10
                    color: Theme.glassFillSubtle
                    border.width: 1
                    border.color: Theme.glassBorder
                    implicitWidth: volRow.implicitWidth + 14

                    RowLayout {
                        id: volRow
                        anchors.centerIn: parent
                        spacing: 4

                        PillButton {
                            icon: bar.isMuted() ? "mute" : "volume"
                            tip: bar.isMuted() ? "Unmute" : "Mute"
                            enabled: !bar.castActive || bar.castVolumeSupported
                            onClicked: {
                                const nextMute = !bar.isMuted()
                                if (bar.castActive && bar.backend !== null) {
                                    bar.castMuted = nextMute
                                    bar.backend.castSetMuted(nextMute)
                                } else if (bar.player) {
                                    bar.player.setProperty("mute", nextMute)
                                }
                                bar.triggerOSD(nextMute ? "mute" : "volume",
                                    nextMute ? "Muted"
                                             : Math.round(bar.vol()) + "%")
                            }
                        }

                        ThemedSlider {
                            id: volSlider
                            Layout.preferredWidth: 52
                            implicitHeight: 18
                            enabled: !bar.castActive || bar.castVolumeSupported
                            from: 0
                            // mpv allows 200; DLNA RenderingControl is 0..100.
                            // Keep the slider honest for the active target.
                            to: bar.castActive ? 100 : 200
                            value: bar.vol()
                            onMoved: {
                                if (bar.castActive && bar.backend !== null) {
                                    bar.castVolume = value
                                    if (bar.castVolumeSupported)
                                        bar.backend.castSetVolume(value)
                                } else if (bar.player) {
                                    bar.player.setProperty("volume", value)
                                }
                                bar.triggerOSD(value <= 0 ? "mute" : "volume",
                                    Math.round(value) + "%")
                            }
                        }

                        Text {
                            text: bar.volReadout()
                            color: Theme.inkFaint
                            font.pixelSize: 10
                            font.bold: true
                            Layout.preferredWidth: 30
                            horizontalAlignment: Text.AlignRight
                        }
                    }
                }

                SquareButton {
                    id: castButton
                    icon: "cast"
                    tip: bar.castConnecting
                         ? "Connecting to " + bar.castDeviceName
                         : (bar.castActive
                            ? "Casting to " + bar.castDeviceName
                            : "Cast to device")
                    opacity: bar.torrentId >= 0 ? 1.0 : 0.45
                    onClicked: bar.openCastMenu()
                }

                SquareButton {
                    icon: "info"
                    tip: "Video details"
                    onClicked: bar.openInfo()
                }

                SquareButton {
                    icon: "gear"
                    tip: "Player settings"
                    onClicked: bar.openSettings()
                }

                SquareButton {
                    icon: bar.fullscreen ? "exit-fullscreen" : "fullscreen"
                    tip: bar.fullscreen ? "Exit Fullscreen" : "Fullscreen"
                    onClicked: bar.toggleFullscreen()
                }
            }
        }
    }

    component PillButton: Rectangle {
        property string icon: ""
        property string tip: ""
        signal clicked()

        width: 26
        height: 26
        radius: 6
        color: btnMouse.containsMouse ? Theme.glassFillHover : "transparent"

        PlayerIcon {
            anchors.centerIn: parent
            kind: parent.icon
            color: btnMouse.containsMouse ? Theme.accent : Theme.inkMuted
            width: 12
            height: 12
        }

        MouseArea {
            id: btnMouse
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: parent.clicked()
        }

        ToolTip.visible: btnMouse.containsMouse && tip.length > 0
        ToolTip.text: tip
        ToolTip.delay: 500
    }

    component TextPillButton: Rectangle {
        property string label: ""
        property string tip: ""
        signal clicked()

        implicitWidth: btnText.implicitWidth + 10
        height: 24
        radius: 6
        color: textBtnMouse.containsMouse ? Theme.glassFillHover : "transparent"

        Text {
            id: btnText
            anchors.centerIn: parent
            text: parent.label
            color: textBtnMouse.containsMouse ? Theme.accent : Theme.inkMuted
            font.pixelSize: 10
            font.bold: true
        }

        MouseArea {
            id: textBtnMouse
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: parent.clicked()
        }

        ToolTip.visible: textBtnMouse.containsMouse && tip.length > 0
        ToolTip.text: tip
        ToolTip.delay: 500
    }

    component SquareButton: Rectangle {
        id: sqBtn
        property string icon: ""
        property string tip: ""
        signal clicked()

        width: 32
        height: 32
        radius: 10
        color: sqMouse.containsMouse
               ? Theme.glassFillHover : Theme.glassFillSubtle
        border.width: 1
        border.color: sqMouse.containsMouse ? Theme.accent : Theme.glassBorder

        Behavior on color { ColorAnimation { duration: 120 } }
        Behavior on border.color { ColorAnimation { duration: 120 } }

        PlayerIcon {
            anchors.centerIn: parent
            kind: sqBtn.icon
            color: sqMouse.containsMouse ? Theme.accent : Theme.ink
            width: 14
            height: 14
        }

        MouseArea {
            id: sqMouse
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: sqBtn.clicked()
        }

        ToolTip.visible: sqMouse.containsMouse && tip.length > 0
        ToolTip.text: tip
        ToolTip.delay: 500
    }
}