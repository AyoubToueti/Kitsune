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
    // True while the modal is switching episodes/files. Report zero position
    // and duration and ignore seeks until the new file is loaded, so the
    // prior episode's paused time is never shown under the new title.
    property bool loading: false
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
    // Whether another episode follows in the same pack (or downloaded list).
    // Drives the manual "Next Ep" control; auto-advance on EOF is owned by
    // the watch modal.
    property bool hasNextEpisode: false
    property string nextEpisodeLabel: ""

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
    // Chromecast device selected from the list but not cast to yet. Audio and
    // subtitle pickers only apply to Chromecast; DLNA starts immediately.
    property string castSelectedLocation: ""
    property string castSelectedName: ""
    property string castSelectedProtocol: ""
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

    // Accordion expand/collapse state for track pickers
    property bool castAudioExpanded: false
    property bool castSubtitleExpanded: false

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
    readonly property bool castTrackPickerVisible: !bar.castActive
        && !bar.castConnecting
        && bar.castSelectedProtocol === "chromecast"
        && bar.castSelectedLocation.length > 0

    signal openSettings()
    signal toggleFullscreen()
    signal triggerOSD(string icon, string label)
    signal skipIntro()
    signal skipEnding()
    signal nextEpisode()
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

    // A status request should always be answered by the backend now, but if
    // one is ever lost the poll loop must not stay blocked forever.
    Timer {
        id: castStatusWatchdog
        interval: 7000
        repeat: false
        running: bar.castStatusPending && bar.castActive
        onTriggered: bar.castStatusPending = false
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
        if (castPopup.visible && bar.castTrackPickerVisible) bar.loadCastTracks()
    }
    onTorrentIdChanged: {
        if (castPopup.visible && bar.castTrackPickerVisible) bar.loadCastTracks()
    }

    Popup {
        id: castPopup
        parent: Overlay.overlay

        readonly property string uiFont: Qt.fontFamilies().indexOf("Inter") >= 0
            ? "Inter" : Qt.application.font.family
        readonly property string monoFont: Qt.fontFamilies().indexOf("JetBrains Mono") >= 0
            ? "JetBrains Mono" : "monospace"
        font.family: uiFont

        // The mockup's `white/x` overlays, derived from ink so they follow the theme.
        function veil(a) { return Qt.rgba(Theme.ink.r, Theme.ink.g, Theme.ink.b, a) }
        function tint(c, a) { return Qt.rgba(c.r, c.g, c.b, a) }

        property point btnPos: Qt.point(0, 0)

        function refreshBtnPos() {
            if (!castPopup.parent || !castButton) return
            const p = castButton.mapToItem(castPopup.parent, 0, 0)
            if (Math.abs(btnPos.x - p.x) > 0.5
                    || Math.abs(btnPos.y - p.y) > 0.5) {
                btnPos = p
            }
        }

        Connections {
            target: castPopup.parent
            enabled: castPopup.visible
            function onWidthChanged() { castPopup.refreshBtnPos() }
            function onHeightChanged() { castPopup.refreshBtnPos() }
        }
        Connections {
            target: bar
            enabled: castPopup.visible
            function onXChanged() { castPopup.refreshBtnPos() }
            function onYChanged() { castPopup.refreshBtnPos() }
            function onWidthChanged() { castPopup.refreshBtnPos() }
        }

        readonly property real maxAbove: castPopup.parent
            ? Math.max(280, btnPos.y - 24)
            : 460

        x: castPopup.parent
            ? Math.max(12, Math.min(castPopup.parent.width - width - 12,
                                    btnPos.x + castButton.width - width))
            : 12
        y: castPopup.parent
            ? Math.max(12, btnPos.y - height - 12)
            : 12
        width: 356
        height: Math.min(maxAbove,
                         castHeader.implicitHeight + 10
                         + castBodyColumn.implicitHeight
                         + castFooter.implicitHeight + 10 + 24)
        modal: true
        focus: true
        closePolicy: Popup.CloseOnEscape | Popup.CloseOnPressOutside

        enter: Transition {
            ParallelAnimation {
                NumberAnimation {
                    property: "opacity"; from: 0; to: 1
                    duration: 180
                    easing.type: Easing.BezierSpline
                    easing.bezierCurve: [0.16, 1, 0.3, 1, 1, 1]
                }
                NumberAnimation {
                    property: "scale"; from: 0.98; to: 1
                    duration: 180
                    easing.type: Easing.BezierSpline
                    easing.bezierCurve: [0.16, 1, 0.3, 1, 1, 1]
                }
            }
        }

        background: Item {
            // Soft drop shadow (0 24px 60px / 75%), no QtQuick.Effects needed.
            Repeater {
                model: 30
                Rectangle {
                    required property int index
                    x: -index
                    y: 24 - index
                    width: parent.width + index * 2
                    height: parent.height + index * 2 - 24
                    radius: 14 + index
                    color: Qt.rgba(0, 0, 0, 0.026 * (1 - index / 30))
                }
            }
            Rectangle {
                anchors.fill: parent
                radius: 14
                color: Theme.surfaceRaised
                border.width: 1
                border.color: castPopup.veil(0.09)
            }
        }
        padding: 12

        onOpened: {
            refreshBtnPos()
            Qt.callLater(refreshBtnPos)
        }

        onClosed: {
            bar.castUrlExpanded = false
            bar.clearCastSelection()
        }

        contentItem: ColumnLayout {
            id: castColumn
            spacing: 0

            // Popup.focus:true hands active focus to the contentItem, so the
            // Keys handlers belong here (a Popup is not an Item and cannot
            // host the attached Keys property).
            function activateCast() {
                if (bar.castTrackPickerVisible && !bar.castBusy) {
                    bar.startSelectedCast()
                    return true
                }
                if (bar.castUrlExpanded && !bar.castActive && !bar.castConnecting) {
                    bar.startManualCast()
                    return true
                }
                return false
            }

            Keys.onReturnPressed: function(event) {
                if (castColumn.activateCast()) event.accepted = true
            }
            Keys.onEnterPressed: function(event) {
                if (castColumn.activateCast()) event.accepted = true
            }

            // ---- Header: title + segmented tabs + close -------------------
            RowLayout {
                id: castHeader
                Layout.fillWidth: true
                Layout.bottomMargin: 10
                spacing: 8

                Text {
                    text: "Cast"
                    color: Theme.ink
                    font.pixelSize: 12
                    font.weight: Font.Bold
                }

                Rectangle {
                    visible: !bar.castActive && !bar.castConnecting
                             && !bar.castTrackPickerVisible
                    Layout.preferredWidth: segRow.implicitWidth + 6
                    Layout.preferredHeight: 25
                    radius: 8
                    color: Theme.surfaceSunken
                    border.width: 1
                    border.color: castPopup.veil(0.07)

                    Row {
                        id: segRow
                        anchors.centerIn: parent

                        Repeater {
                            model: ["Devices", "Direct URL"]

                            Rectangle {
                                id: segTab
                                required property string modelData
                                required property int index
                                readonly property bool current:
                                    bar.castUrlExpanded === (index === 1)
                                width: segLabel.implicitWidth + 16
                                height: 19
                                radius: 6
                                color: current ? Theme.surfaceHover : "transparent"
                                Behavior on color { ColorAnimation { duration: 150 } }

                                Text {
                                    id: segLabel
                                    anchors.centerIn: parent
                                    text: segTab.modelData
                                    color: segTab.current || segMouse.containsMouse
                                           ? Theme.ink : Theme.inkMuted
                                    font.pixelSize: 10
                                    font.weight: Font.DemiBold
                                }

                                MouseArea {
                                    id: segMouse
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: {
                                        bar.castUrlExpanded = segTab.index === 1
                                        if (bar.castUrlExpanded) {
                                            bar.clearCastSelection()
                                            castManualField.forceActiveFocus()
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                RowLayout {
                    visible: bar.castDiscovering
                    Layout.alignment: Qt.AlignVCenter
                    spacing: 6

                    Item {
                        Layout.preferredWidth: 20
                        Layout.preferredHeight: 20

                        CastRadarPulse {
                            anchors.centerIn: parent
                            active: bar.castDiscovering && castPopup.visible
                            scale: 0.72
                        }
                    }

                    Text {
                        text: "Scanning network…"
                        color: Theme.inkMuted
                        font.pixelSize: 10
                        font.weight: Font.DemiBold
                    }
                }

                Item { Layout.fillWidth: true }

                Rectangle {
                    Layout.preferredWidth: 24
                    Layout.preferredHeight: 24
                    radius: 6
                    color: closePopupMouse.containsMouse
                           ? castPopup.veil(0.10) : "transparent"

                    Text {
                        anchors.centerIn: parent
                        text: "✕"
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

            // ---- Body (scrolls only if the window is too short) -----------
            Flickable {
                id: castFlick
                Layout.fillWidth: true
                Layout.fillHeight: true
                Layout.preferredHeight: castBodyColumn.implicitHeight
                contentWidth: width
                contentHeight: castBodyColumn.implicitHeight
                clip: true
                boundsBehavior: Flickable.StopAtBounds
                ScrollBar.vertical: CastScrollBar {}

                ColumnLayout {
                    id: castBodyColumn
                    width: castFlick.width
                    spacing: 0

                    // ---- Active / connecting status card ------------------
                    Rectangle {
                        visible: bar.castActive || bar.castConnecting
                        Layout.fillWidth: true
                        Layout.bottomMargin: 8
                        implicitHeight: 54
                        radius: 10
                        color: Theme.surfaceSunken
                        border.width: 1
                        border.color: castPopup.tint(Theme.accent, 0.30)

                        RowLayout {
                            anchors.fill: parent
                            anchors.margins: 11
                            spacing: 10

                            Rectangle {
                                Layout.preferredWidth: 32
                                Layout.preferredHeight: 32
                                radius: 8
                                color: castPopup.tint(Theme.accent, 0.15)

                                PlayerIcon {
                                    anchors.centerIn: parent
                                    kind: "cast"
                                    color: Theme.accent
                                    width: 16; height: 16
                                }
                            }

                            ColumnLayout {
                                Layout.fillWidth: true
                                spacing: 0

                                Text {
                                    Layout.fillWidth: true
                                    text: bar.castDeviceName.length > 0
                                          ? bar.castDeviceName
                                          : (bar.castConnecting ? "Connecting…" : "Casting")
                                    color: Theme.ink
                                    font.pixelSize: 12
                                    font.weight: Font.Bold
                                    elide: Text.ElideRight
                                }

                                Text {
                                    Layout.fillWidth: true
                                    text: !bar.castActive ? "Connecting…"
                                          : !bar.castReachable
                                            ? (bar.castWarning.length > 0
                                               ? "Waiting (firewall?)"
                                               : "Waiting for renderer…")
                                          : bar.fmt(bar.castDisplayPosition)
                                            + (bar.castPaused ? " · Paused" : " · Casting")
                                    color: Theme.accent
                                    font.pixelSize: 10
                                    font.family: castPopup.monoFont
                                    elide: Text.ElideRight
                                }
                            }

                            Rectangle {
                                Layout.preferredWidth: castStopLabel.implicitWidth + 20
                                Layout.preferredHeight: 28
                                radius: 8
                                color: castPopup.tint(Theme.danger,
                                           castStopMouse.containsMouse ? 0.25 : 0.15)

                                Text {
                                    id: castStopLabel
                                    anchors.centerIn: parent
                                    text: bar.castConnecting ? "Cancel"
                                          : (bar.castBusy ? "Stopping…" : "Stop")
                                    color: Theme.danger
                                    font.pixelSize: 10
                                    font.weight: Font.Bold
                                }

                                MouseArea {
                                    id: castStopMouse
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    enabled: !bar.castBusy || bar.castConnecting
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: bar.stopCast()
                                }
                            }
                        }
                    }

                    // ---- Error / firewall warning block -------------------
                    Rectangle {
                        visible: bar.castError.length > 0 || bar.castWarning.length > 0
                        Layout.fillWidth: true
                        Layout.bottomMargin: 8
                        implicitHeight: alertCol.implicitHeight + 22
                        radius: 8
                        color: castPopup.tint(Theme.danger, 0.08)
                        border.width: 1
                        border.color: castPopup.tint(Theme.danger, 0.30)

                        ColumnLayout {
                            id: alertCol
                            x: 11; y: 11
                            width: parent.width - 22
                            spacing: 6

                            Text {
                                visible: bar.castError.length > 0
                                Layout.fillWidth: true
                                text: bar.castError
                                color: Theme.danger
                                font.pixelSize: 10
                                font.weight: Font.Medium
                                wrapMode: Text.WordWrap
                            }

                            Text {
                                visible: bar.castWarning.length > 0
                                Layout.fillWidth: true
                                text: bar.castWarning
                                color: Theme.danger
                                font.pixelSize: 10
                                font.weight: Font.Medium
                                wrapMode: Text.WordWrap
                            }

                            Row {
                                visible: bar.castWarning.length > 0
                                         && bar.castLanIp.length > 0
                                Text {
                                    text: "Bridge: "
                                    color: Theme.inkMuted
                                    font.pixelSize: 10
                                }
                                Text {
                                    text: bar.castLanIp
                                          + (bar.castPort > 0 ? ":" + bar.castPort : "")
                                    color: Theme.ink
                                    font.pixelSize: 10
                                    font.family: castPopup.monoFont
                                }
                            }

                            Rectangle {
                                visible: bar.castWarning.length > 0
                                         && bar.castTestUrl.length > 0
                                Layout.fillWidth: true
                                implicitHeight: testUrlText.implicitHeight + 12
                                radius: 4
                                color: Qt.rgba(0, 0, 0, 0.30)

                                TextEdit {
                                    id: testUrlText
                                    x: 6; y: 6
                                    width: parent.width - 12
                                    text: bar.castTestUrl
                                    textFormat: TextEdit.PlainText
                                    readOnly: true
                                    selectByMouse: true
                                    selectionColor: castPopup.tint(Theme.accent, 0.30)
                                    color: Theme.ink
                                    font.pixelSize: 9
                                    font.family: castPopup.monoFont
                                    wrapMode: TextEdit.WrapAnywhere
                                }
                            }

                            Text {
                                visible: bar.castWarning.length > 0
                                         && bar.castTestUrl.length > 0
                                Layout.fillWidth: true
                                text: "Open this URL from the renderer's network to test firewall access."
                                color: Theme.inkFaint
                                font.pixelSize: 9
                                wrapMode: Text.WordWrap
                            }
                        }
                    }

                    // ---- Devices tab --------------------------------------
                    ColumnLayout {
                        visible: !bar.castActive && !bar.castConnecting
                                 && !bar.castTrackPickerVisible && !bar.castUrlExpanded
                        Layout.fillWidth: true
                        spacing: 6

                        RowLayout {
                            visible: !bar.castDiscovering
                                     && bar.castDevices.length === 0
                                     && bar.castError.length === 0
                                     && bar.castWarning.length === 0
                            Layout.topMargin: 16
                            Layout.bottomMargin: 16
                            Layout.alignment: Qt.AlignHCenter
                            spacing: 10

                            Text {
                                Layout.alignment: Qt.AlignVCenter
                                text: "No cast devices found"
                                color: Theme.inkMuted
                                font.pixelSize: 11
                            }
                        }

                        Repeater {
                            model: bar.castDevices

                            delegate: Rectangle {
                                id: castDeviceRow
                                required property var modelData
                                readonly property string protocol:
                                    String(modelData.protocol || "").toLowerCase()
                                    || bar.castProtocolForLocation(modelData.location)
                                readonly property bool isChromecast:
                                    protocol === "chromecast"
                                readonly property string hostLabel: {
                                    const loc = String(modelData.location || "")
                                    const m = loc.match(/\/\/([^\/:]+)/)
                                    return m && m[1] ? m[1] : ""
                                }

                                Layout.fillWidth: true
                                implicitHeight: 44
                                radius: 10
                                color: castDeviceMouse.containsMouse
                                       ? castPopup.veil(0.06) : Theme.surfaceSunken
                                border.width: 1
                                border.color: castDeviceMouse.containsMouse
                                              ? castPopup.tint(Theme.accent, 0.40)
                                              : castPopup.veil(0.06)
                                Behavior on color { ColorAnimation { duration: 150 } }
                                Behavior on border.color { ColorAnimation { duration: 150 } }

                                RowLayout {
                                    anchors.fill: parent
                                    anchors.leftMargin: 11
                                    anchors.rightMargin: 11
                                    spacing: 8

                                    PlayerIcon {
                                        Layout.preferredWidth: 16
                                        Layout.preferredHeight: 16
                                        Layout.rightMargin: 2
                                        kind: "cast"
                                        color: Theme.accent
                                    }

                                    ColumnLayout {
                                        Layout.fillWidth: true
                                        spacing: 0

                                        Text {
                                            Layout.fillWidth: true
                                            text: castDeviceRow.modelData.name || "Unnamed device"
                                            color: Theme.ink
                                            font.pixelSize: 12
                                            font.weight: Font.DemiBold
                                            elide: Text.ElideRight
                                        }
                                        Text {
                                            visible: text.length > 0
                                            Layout.fillWidth: true
                                            text: castDeviceRow.hostLabel
                                            color: Theme.inkFaint
                                            font.pixelSize: 9
                                            font.family: castPopup.monoFont
                                            elide: Text.ElideRight
                                        }
                                    }

                                    Rectangle {
                                        Layout.preferredWidth: actionText.implicitWidth + 16
                                        Layout.preferredHeight: 18
                                        radius: 6
                                        color: castDeviceRow.isChromecast
                                               ? castPopup.tint(Theme.accent, 0.15)
                                               : castPopup.veil(0.06)

                                        Text {
                                            id: actionText
                                            anchors.centerIn: parent
                                            text: castDeviceRow.isChromecast
                                                  ? "Setup ›" : "Cast →"
                                            color: castDeviceRow.isChromecast
                                                   ? Theme.accent : Theme.inkMuted
                                            font.pixelSize: 9
                                            font.weight: Font.Bold
                                        }
                                    }
                                }

                                MouseArea {
                                    id: castDeviceMouse
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    enabled: !bar.castBusy
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: bar.chooseCastDevice(
                                        castDeviceRow.modelData.location,
                                        castDeviceRow.modelData.name || "",
                                        castDeviceRow.modelData.protocol || "")
                                }
                            }
                        }
                    }

                    // ---- Direct URL tab -----------------------------------
                    Rectangle {
                        visible: bar.castUrlExpanded
                                 && !bar.castActive && !bar.castConnecting
                                 && !bar.castTrackPickerVisible
                        Layout.fillWidth: true
                        implicitHeight: urlCol.implicitHeight + 22
                        radius: 10
                        color: Theme.surfaceSunken
                        border.width: 1
                        border.color: castPopup.veil(0.06)

                        ColumnLayout {
                            id: urlCol
                            x: 11; y: 11
                            width: parent.width - 22
                            spacing: 8

                            Text {
                                Layout.fillWidth: true
                                text: "Renderer Address (Chromecast or DLNA XML)"
                                color: Theme.inkMuted
                                font.pixelSize: 10
                                font.weight: Font.DemiBold
                                wrapMode: Text.WordWrap
                            }

                            TextField {
                                id: castManualField
                                Layout.fillWidth: true
                                Layout.preferredHeight: 32
                                leftPadding: 10
                                rightPadding: 10
                                topPadding: 0
                                bottomPadding: 0
                                verticalAlignment: TextInput.AlignVCenter
                                color: Theme.ink
                                placeholderText: "chromecast://192.168.1.20:8009"
                                placeholderTextColor: Theme.inkFaint
                                font.pixelSize: 11
                                font.family: castPopup.monoFont
                                text: bar.castManualLocation
                                onTextChanged: bar.castManualLocation = text
                                onAccepted: bar.startManualCast()
                                background: Rectangle {
                                    radius: 8
                                    color: Theme.surface
                                    border.width: 1
                                    border.color: castManualField.activeFocus
                                                  ? Theme.accent : castPopup.veil(0.10)
                                }
                            }

                            Rectangle {
                                Layout.fillWidth: true
                                implicitHeight: 32
                                radius: 8
                                color: castManualMouse.containsMouse
                                       ? Theme.accentHover : Theme.accent

                                Text {
                                    anchors.centerIn: parent
                                    text: "Connect & Cast"
                                    color: "white"
                                    font.pixelSize: 11
                                    font.weight: Font.Bold
                                }

                                MouseArea {
                                    id: castManualMouse
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    enabled: !bar.castBusy
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: bar.startManualCast()
                                }
                            }
                        }
                    }

                    // ---- Chromecast: selected device + track accordions ---
                    ColumnLayout {
                        visible: bar.castTrackPickerVisible
                        Layout.fillWidth: true
                        spacing: 8

                        Rectangle {
                            Layout.fillWidth: true
                            implicitHeight: 34
                            radius: 8
                            color: castPopup.tint(Theme.accent, 0.10)
                            border.width: 1
                            border.color: castPopup.tint(Theme.accent, 0.30)

                            RowLayout {
                                anchors.fill: parent
                                anchors.leftMargin: 11
                                anchors.rightMargin: 11
                                spacing: 8

                                PlayerIcon {
                                    Layout.preferredWidth: 14
                                    Layout.preferredHeight: 14
                                    kind: "cast"
                                    color: Theme.accent
                                }

                                Text {
                                    Layout.fillWidth: true
                                    text: bar.castSelectedName
                                    color: Theme.ink
                                    font.pixelSize: 12
                                    font.weight: Font.Bold
                                    elide: Text.ElideRight
                                }

                                Text {
                                    text: "Change"
                                    color: changeMouse.containsMouse
                                           ? Theme.ink : Theme.inkMuted
                                    font.pixelSize: 10
                                    font.weight: Font.DemiBold

                                    MouseArea {
                                        id: changeMouse
                                        anchors.fill: parent
                                        anchors.margins: -6
                                        hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: bar.clearCastSelection()
                                    }
                                }
                            }
                        }

                        // Track read failure, with retry
                        Rectangle {
                            visible: bar.castTracksState === "failed"
                            Layout.fillWidth: true
                            implicitHeight: trackErrRow.implicitHeight + 18
                            radius: 10
                            color: Theme.surfaceSunken
                            border.width: 1
                            border.color: castPopup.veil(0.07)

                            RowLayout {
                                id: trackErrRow
                                x: 11; y: 9
                                width: parent.width - 22
                                spacing: 8

                                Text {
                                    Layout.fillWidth: true
                                    text: "Couldn't read tracks (defaults will be used)."
                                    color: Theme.inkMuted
                                    font.pixelSize: 10
                                    wrapMode: Text.WordWrap
                                }

                                Text {
                                    text: "Retry"
                                    color: retryMouse.containsMouse
                                           ? Theme.accent : Theme.inkMuted
                                    font.pixelSize: 10
                                    font.weight: Font.DemiBold

                                    MouseArea {
                                        id: retryMouse
                                        anchors.fill: parent
                                        anchors.margins: -6
                                        hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: bar.loadCastTracks()
                                    }
                                }
                            }
                        }

                        CastAccordion {
                            visible: bar.castTracksState !== "failed"
                            Layout.fillWidth: true
                            label: "Audio"
                            value: bar.selectedCastAudioSummary()
                            expanded: bar.castAudioExpanded
                            onToggled: {
                                bar.castAudioExpanded = !bar.castAudioExpanded
                                if (bar.castAudioExpanded) bar.castSubtitleExpanded = false
                            }

                            Repeater {
                                model: (bar.castTracksState === "waiting"
                                        || bar.castTracksState === "loading") ? 2 : 0
                                CastTrackSkeleton {}
                            }

                            Repeater {
                                model: (bar.castTracksState === "ready"
                                        || bar.castTracksState === "empty")
                                       ? bar.castAudioTracks : []

                                delegate: CastTrackRow {
                                    required property var modelData
                                    track: modelData
                                    selected: bar.castAudioId === modelData.id
                                    onClicked: {
                                        bar.selectCastAudio(modelData.id)
                                        bar.castAudioExpanded = false
                                    }
                                }
                            }

                            Text {
                                visible: (bar.castTracksState === "ready"
                                          || bar.castTracksState === "empty")
                                         && bar.castAudioTracks.length === 0
                                width: parent ? parent.width : 0
                                padding: 8
                                text: "No audio tracks found."
                                color: Theme.inkMuted
                                font.pixelSize: 10
                            }
                        }

                        CastAccordion {
                            visible: bar.castTracksState !== "failed"
                            Layout.fillWidth: true
                            label: "Subtitles"
                            value: bar.selectedCastSubtitleSummary()
                            expanded: bar.castSubtitleExpanded
                            onToggled: {
                                bar.castSubtitleExpanded = !bar.castSubtitleExpanded
                                if (bar.castSubtitleExpanded) bar.castAudioExpanded = false
                            }

                            Repeater {
                                model: (bar.castTracksState === "waiting"
                                        || bar.castTracksState === "loading") ? 2 : 0
                                CastTrackSkeleton {}
                            }

                            CastTrackRow {
                                visible: bar.castTracksState === "ready"
                                         || bar.castTracksState === "empty"
                                track: ({ label: "Off" })
                                selected: bar.castSubtitleId === "off"
                                minHeight: 36
                                onClicked: {
                                    bar.selectCastSubtitle("off")
                                    bar.castSubtitleExpanded = false
                                }
                            }

                            Repeater {
                                model: (bar.castTracksState === "ready"
                                        || bar.castTracksState === "empty")
                                       ? bar.castSubtitleTracks : []

                                delegate: CastTrackRow {
                                    required property var modelData
                                    track: modelData
                                    selected: bar.castSubtitleId === modelData.id
                                    isSubtitle: true
                                    onClicked: {
                                        bar.selectCastSubtitle(modelData.id)
                                        bar.castSubtitleExpanded = false
                                    }
                                }
                            }
                        }

                        Rectangle {
                            Layout.fillWidth: true
                            implicitHeight: 34
                            radius: 9
                            color: castConfirmMouse.containsMouse
                                   ? Theme.accentHover : Theme.accent

                            Text {
                                anchors.centerIn: parent
                                text: "Cast Now"
                                color: "white"
                                font.pixelSize: 11
                                font.weight: Font.Bold
                            }

                            MouseArea {
                                id: castConfirmMouse
                                anchors.fill: parent
                                hoverEnabled: true
                                enabled: !bar.castBusy
                                cursorShape: Qt.PointingHandCursor
                                onClicked: bar.startSelectedCast()
                            }
                        }
                    }
                }
            }

            // ---- Footer ---------------------------------------------------
            ColumnLayout {
                id: castFooter
                Layout.fillWidth: true
                Layout.topMargin: 10
                spacing: 8

                Rectangle {
                    Layout.fillWidth: true
                    implicitHeight: 1
                    color: castPopup.veil(0.06)
                }

                RowLayout {
                    Layout.fillWidth: true

                    Text {
                        text: "↻ Rescan"
                        color: rescanMouse.containsMouse ? Theme.accent : Theme.inkMuted
                        font.pixelSize: 10
                        font.weight: Font.DemiBold

                        MouseArea {
                            id: rescanMouse
                            anchors.fill: parent
                            anchors.margins: -4
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: {
                                if (bar.castActive || bar.castConnecting
                                        || bar.castBusy || bar.castDiscovering) return
                                bar.castUrlExpanded = false
                                bar.discoverCasts()
                            }
                        }
                    }

                    Item { Layout.fillWidth: true }

                    Text {
                        text: "Troubleshoot"
                        color: footerHelpMouse.containsMouse ? Theme.accent : Theme.inkMuted
                        font.pixelSize: 10
                        font.weight: Font.DemiBold

                        MouseArea {
                            id: footerHelpMouse
                            anchors.fill: parent
                            anchors.margins: -4
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: {
                                if (bar.castWarning.length > 0
                                        && bar.castHelpCommands.length > 0)
                                    bar.openCastHelpWithNetwork()
                                else
                                    bar.openCastHelp()
                            }
                        }
                    }
                }
            }
        }
    }

    component CastScrollBar: ScrollBar {
        id: castBar
        policy: ScrollBar.AsNeeded
        padding: 0
        minimumSize: 0.1
        contentItem: Rectangle {
            implicitWidth: 5
            implicitHeight: 5
            radius: 2.5
            visible: castBar.size < 1.0
            color: Qt.rgba(Theme.ink.r, Theme.ink.g, Theme.ink.b,
                           castBar.hovered || castBar.pressed ? 0.24 : 0.12)
        }
        background: Item {}
    }

    // Collapsible "AUDIO / SUBTITLES" card. Children go into the scrolling body.
    component CastAccordion: Rectangle {
        id: acc

        property string label: ""
        property string value: ""
        property bool expanded: false
        default property alias rows: accRows.data
        signal toggled()

        implicitHeight: 48 + (expanded ? accBody.height + 1 : 0)
        radius: 10
        color: Theme.surfaceSunken
        border.width: 1
        border.color: Qt.rgba(Theme.ink.r, Theme.ink.g, Theme.ink.b, 0.07)
        clip: true

        Rectangle {
            x: 1; y: 1
            width: parent.width - 2
            height: 46
            radius: 9
            color: accMouse.containsMouse
                   ? Qt.rgba(Theme.ink.r, Theme.ink.g, Theme.ink.b, 0.03)
                   : "transparent"

            Column {
                anchors.left: parent.left
                anchors.leftMargin: 10
                anchors.right: accChevron.left
                anchors.rightMargin: 8
                anchors.verticalCenter: parent.verticalCenter

                Text {
                    width: parent.width
                    text: acc.label
                    color: Theme.inkFaint
                    font.pixelSize: 9
                    font.weight: Font.Bold
                    font.capitalization: Font.AllUppercase
                    font.letterSpacing: 0.45
                }
                Text {
                    width: parent.width
                    text: acc.value
                    color: Theme.ink
                    font.pixelSize: 11
                    font.weight: Font.DemiBold
                    elide: Text.ElideRight
                }
            }

            Text {
                id: accChevron
                anchors.right: parent.right
                anchors.rightMargin: 10
                anchors.verticalCenter: parent.verticalCenter
                text: acc.expanded ? "▴" : "▾"
                color: Theme.inkMuted
                font.pixelSize: 12
            }

            MouseArea {
                id: accMouse
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: acc.toggled()
            }
        }

        Rectangle {
            visible: acc.expanded
            x: 1; y: 47
            width: parent.width - 2
            height: 1
            color: Qt.rgba(Theme.ink.r, Theme.ink.g, Theme.ink.b, 0.06)
        }

        Flickable {
            id: accBody
            visible: acc.expanded
            x: 1; y: 48
            width: parent.width - 2
            height: Math.min(144, contentHeight)
            contentWidth: width
            contentHeight: accRows.implicitHeight + 10
            clip: true
            boundsBehavior: Flickable.StopAtBounds
            ScrollBar.vertical: CastScrollBar {}

            Column {
                id: accRows
                x: 6; y: 4
                width: accBody.width - 12
                spacing: 2
            }
        }
    }

    // Track row shared by the audio and subtitle lists. Fields the backend
    // doesn't send (codec, channels, source, isDefault, ...) are optional.
    component CastTrackRow: Rectangle {
        id: trackRow

        property var track: null
        property bool selected: false
        property bool isSubtitle: false
        property real minHeight: 38
        signal clicked()

        readonly property string metaText: {
            const t = trackRow.track
            if (!t) return ""
            return [t.codec, t.channels, t.format, t.source]
                .filter(v => !!v).join(" · ")
        }

        width: parent ? parent.width : 0
        height: Math.max(minHeight, trackText.implicitHeight + 19)
        radius: 8
        color: selected
               ? Qt.rgba(Theme.accent.r, Theme.accent.g, Theme.accent.b, 0.10)
               : (rowMouse.containsMouse
                  ? Qt.rgba(Theme.ink.r, Theme.ink.g, Theme.ink.b, 0.05)
                  : "transparent")
        border.width: 1
        border.color: selected
                      ? Qt.rgba(Theme.accent.r, Theme.accent.g, Theme.accent.b, 0.40)
                      : "transparent"
        Behavior on color { ColorAnimation { duration: 150 } }

        RowLayout {
            anchors.fill: parent
            anchors.leftMargin: 9
            anchors.rightMargin: 9
            spacing: 10

            Rectangle {
                Layout.preferredWidth: 14
                Layout.preferredHeight: 14
                Layout.alignment: Qt.AlignVCenter
                radius: 7
                color: trackRow.selected ? Theme.accent : "transparent"
                border.width: 1.5
                border.color: trackRow.selected
                              ? Theme.accent
                              : Qt.rgba(Theme.ink.r, Theme.ink.g, Theme.ink.b, 0.20)

                Rectangle {
                    visible: trackRow.selected
                    anchors.centerIn: parent
                    width: 6; height: 6; radius: 3
                    color: Theme.surfaceRaised
                }
            }

            ColumnLayout {
                id: trackText
                Layout.fillWidth: true
                Layout.alignment: Qt.AlignVCenter
                spacing: 2

                RowLayout {
                    Layout.fillWidth: true
                    spacing: 6

                    Text {
                        Layout.fillWidth: true
                        Layout.maximumWidth: Math.ceil(implicitWidth)
                        text: trackRow.track ? (trackRow.track.label || "Track") : ""
                        color: trackRow.selected ? Theme.accent : Theme.ink
                        font.pixelSize: 11
                        font.weight: Font.Medium
                        elide: Text.ElideRight
                    }

                    CastBadge {
                        visible: !!(trackRow.track && trackRow.track.isDefault === true)
                        text: "Default"
                        ink: Theme.accent
                        fill: Qt.rgba(Theme.accent.r, Theme.accent.g, Theme.accent.b, 0.15)
                        line: Qt.rgba(Theme.accent.r, Theme.accent.g, Theme.accent.b, 0.40)
                    }
                    CastBadge {
                        visible: trackRow.isSubtitle
                                 && !!(trackRow.track && trackRow.track.isSDH === true)
                        text: "SDH"
                        ink: Theme.inkMuted
                        fill: "transparent"
                        line: Qt.rgba(Theme.ink.r, Theme.ink.g, Theme.ink.b, 0.15)
                    }
                    CastBadge {
                        visible: trackRow.isSubtitle
                                 && !!(trackRow.track && trackRow.track.isForced === true)
                        text: "Forced"
                        ink: Theme.healthYellow
                        fill: Qt.rgba(Theme.healthYellow.r, Theme.healthYellow.g,
                                      Theme.healthYellow.b, 0.10)
                        line: Qt.rgba(Theme.healthYellow.r, Theme.healthYellow.g,
                                      Theme.healthYellow.b, 0.35)
                    }

                    Item { Layout.fillWidth: true }
                }

                Text {
                    visible: trackRow.metaText.length > 0
                    Layout.fillWidth: true
                    text: trackRow.metaText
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

    component CastBadge: Rectangle {
        id: badge
        property string text: ""
        property color ink: "white"
        property color fill: "transparent"
        property color line: "transparent"

        implicitWidth: badgeLabel.implicitWidth + 14
        implicitHeight: 14
        radius: 4
        color: fill
        border.width: 1
        border.color: line

        Text {
            id: badgeLabel
            anchors.centerIn: parent
            text: badge.text
            color: badge.ink
            font.pixelSize: 8
            font.weight: Font.Bold
            font.capitalization: Font.AllUppercase
            font.letterSpacing: 0.4
        }
    }

    component CastTrackSkeleton: Item {
        id: skel
        width: parent ? parent.width : 0
        height: 36

        SequentialAnimation on opacity {
            loops: Animation.Infinite
            running: skel.visible
            NumberAnimation { from: 0.35; to: 0.85; duration: 800; easing.type: Easing.InOutSine }
            NumberAnimation { from: 0.85; to: 0.35; duration: 800; easing.type: Easing.InOutSine }
        }

        Rectangle {
            id: skelDot
            x: 8
            anchors.verticalCenter: parent.verticalCenter
            width: 14; height: 14; radius: 7
            color: Qt.rgba(Theme.ink.r, Theme.ink.g, Theme.ink.b, 0.10)
        }

        Column {
            anchors.left: skelDot.right
            anchors.leftMargin: 10
            anchors.verticalCenter: parent.verticalCenter
            spacing: 6

            Rectangle {
                width: 112; height: 8; radius: 4
                color: Qt.rgba(Theme.ink.r, Theme.ink.g, Theme.ink.b, 0.10)
            }
            Rectangle {
                width: 64; height: 6; radius: 3
                color: Qt.rgba(Theme.ink.r, Theme.ink.g, Theme.ink.b, 0.06)
            }
        }
    }

    // Two expanding accent rings + a static core, used in the Devices tab
    // while `bar.castDiscovering` is true. Mirrors the CSS reference:
    // each ring scales 0.18 -> 1.0 and fades 0.85 -> 0 over 2s, with the
    // second ring delayed by 1s (one half-cycle) so the pulses alternate.
    // The delay is a one-shot Timer, not an in-loop PauseAnimation — an
    // in-loop pause would make the second ring fire every 3s instead of 2s.
    component CastRadarPulse: Item {
        id: radar
        width: 28
        height: 28
        property bool active: false

        // Halo behind the core (approximates the CSS box-shadow glow without
        // needing QtQuick.Effects).
        Rectangle {
            anchors.centerIn: parent
            width: 14
            height: 14
            radius: 7
            color: Qt.rgba(Theme.accent.r, Theme.accent.g, Theme.accent.b, 0.22)
        }

        Rectangle {
            anchors.centerIn: parent
            width: 6
            height: 6
            radius: 3
            color: Theme.accent
        }

        // Ring A — fires immediately when active.
        Rectangle {
            id: ringA
            anchors.centerIn: parent
            width: 28
            height: 28
            radius: width / 2
            color: "transparent"
            border.width: 1.5
            border.color: Theme.accent
            antialiasing: true
            opacity: 0
            scale: 0.18
            transformOrigin: Item.Center

            SequentialAnimation {
                id: ringAAnim
                loops: Animation.Infinite
                running: radar.active
                ParallelAnimation {
                    NumberAnimation {
                        target: ringA; property: "scale"
                        from: 0.18; to: 1.0; duration: 2000
                        easing.type: Easing.OutCubic
                    }
                    NumberAnimation {
                        target: ringA; property: "opacity"
                        from: 0.85; to: 0; duration: 2000
                        easing.type: Easing.OutCubic
                    }
                }
            }
        }

        // Ring B — starts one second after Ring A, then loops at the same
        // 2s period so the two pulses stay half a cycle apart.
        Rectangle {
            id: ringB
            anchors.centerIn: parent
            width: 28
            height: 28
            radius: width / 2
            color: "transparent"
            border.width: 1.5
            border.color: Theme.accent
            antialiasing: true
            opacity: 0
            scale: 0.18
            transformOrigin: Item.Center

            SequentialAnimation {
                id: ringBAnim
                loops: Animation.Infinite
                ParallelAnimation {
                    NumberAnimation {
                        target: ringB; property: "scale"
                        from: 0.18; to: 1.0; duration: 2000
                        easing.type: Easing.OutCubic
                    }
                    NumberAnimation {
                        target: ringB; property: "opacity"
                        from: 0.85; to: 0; duration: 2000
                        easing.type: Easing.OutCubic
                    }
                }
            }
        }

        Timer {
            id: ringBDelay
            interval: 1000
            repeat: false
            running: radar.active
            onTriggered: ringBAnim.start()
        }

        // Clean up when discovery ends so a later rescan starts from a clean
        // slate (rings hidden, animations stopped, delay timer re-armed).
        onActiveChanged: {
            if (!radar.active) {
                ringAAnim.stop()
                ringBAnim.stop()
                ringBDelay.stop()
                ringA.opacity = 0
                ringB.opacity = 0
                ringA.scale = 0.18
                ringB.scale = 0.18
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
            if (!bar.castDiscovering) return
            try {
                bar.castDevices = JSON.parse(json) || []
            } catch (e) {
                bar.castDevices = []
                bar.castError = "Could not read the renderer list"
            }
        }

        function onCastDiscoveryFinished() {
            if (!bar.castDiscovering) return
            bar.castDiscovering = false
        }

        function onCastDiscoveryFailed(message) {
            if (!bar.castDiscovering) return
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
            bar.castStatusPending = false
            bar.clearCastSelection()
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
            if (castPopup.visible) castPopup.close()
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
                if (status.stale === true) return
                if (!bar.castActive) return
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
            bar.finishCast(positionSecs, bar.castResumeOnStop, "Cast stopped")
        }

        function onCastRemoteEnded(positionSecs, reason) {
            if (!bar.castActive && !bar.castConnecting) return
            let message = "Playback ended on TV"
            if (reason === "finished")
                message = "Playback finished on TV"
            else if (reason === "app_closed")
                message = "The TV closed the cast app"
            else if (reason === "unreachable")
                message = "Lost connection to TV"
            else if (reason === "failed")
                message = "Playback failed on TV"
            else if (reason === "interrupted")
                message = "Playback was interrupted on TV"
            bar.finishCast(positionSecs, reason !== "finished", message)
        }
    }

    onPlayerChanged: if (bar.player) bar.syncChapterList()
    onLoadingChanged: {
        if (bar.loading) {
            bar.chapterList = []
            bar.closeChapterMenu()
        } else if (bar.player) {
            bar.syncChapterList()
        }
    }

    function syncChapterList() {
        if (bar.loading || !bar.player || bar.player.chapterList === undefined) {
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
        if (bar.loading) return 0
        return bar.player !== null ? bar.player.position : 0
    }
    function dur() {
        if (bar.castViewActive) return bar.castDuration
        if (bar.loading) return 0
        return bar.player !== null ? bar.player.duration : 0
    }
    function isPaused() {
        if (bar.castViewActive) return bar.castActive ? bar.castPaused : false
        if (bar.loading) return true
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
        if (bar.loading) return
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
        if (bar.loading) return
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

    function castProtocolForLocation(location) {
        const value = String(location || "").trim().toLowerCase()
        if (value.indexOf("chromecast://") === 0
                || value.indexOf("cast://") === 0) {
            return "chromecast"
        }
        return "dlna"
    }

    // Pick a renderer from the list or the manual location field. DLNA starts
    // immediately with the renderer's defaults; Chromecast is selected first
    // so the audio/subtitle picker can appear before the Cast button.
    function chooseCastDevice(location, name, protocol) {
        const target = String(location || "").trim()
        if (target.length === 0) return
        if (bar.castDiscovering) bar.stopCastDiscovery()
        const resolved = String(protocol || "").toLowerCase()
                         || bar.castProtocolForLocation(target)
        if (resolved === "chromecast") {
            bar.selectCastTarget(target, name, resolved)
        } else {
            bar.startCast(target, name, resolved)
        }
    }

    function selectCastTarget(location, name, protocol) {
        bar.castSelectedLocation = location
        bar.castSelectedName = String(name || "").length > 0
                ? String(name) : "Chromecast"
        bar.castSelectedProtocol = protocol || "chromecast"
        bar.castUrlExpanded = false
        bar.castError = ""
        bar.loadCastTracks()
    }

    function clearCastSelection() {
        bar.castSelectedLocation = ""
        bar.castSelectedName = ""
        bar.castSelectedProtocol = ""
        bar.castAudioExpanded = false
        bar.castSubtitleExpanded = false
    }

    function startSelectedCast() {
        if (bar.castSelectedLocation.length === 0) return
        bar.startCast(bar.castSelectedLocation, bar.castSelectedName,
                      bar.castSelectedProtocol)
    }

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

    function selectCastAudio(id) {
        if (bar.castAudioId === id) return
        bar.castAudioId = id
    }

    function selectCastSubtitle(id) {
        if (bar.castSubtitleId === id) return
        bar.castSubtitleId = id
    }

    function selectedCastAudioSummary() {
        if (bar.castTracksState === "loading") return "Loading…"
        if (bar.castTracksState === "waiting") return "Waiting for file…"
        if (bar.castTracksState === "failed") return "Unavailable"
        for (var i = 0; i < bar.castAudioTracks.length; i++) {
            if (bar.castAudioTracks[i].id === bar.castAudioId) {
                return bar.castAudioTracks[i].label || "Track " + (i + 1)
            }
        }
        return bar.castAudioTracks.length > 0 ? "Auto" : "Default"
    }

    function selectedCastSubtitleSummary() {
        if (bar.castTracksState === "loading") return "Loading…"
        if (bar.castTracksState === "waiting") return "Waiting for file…"
        if (bar.castTracksState === "failed") return "Unavailable"
        if (bar.castSubtitleId === "off") return "Off"
        for (var i = 0; i < bar.castSubtitleTracks.length; i++) {
            if (bar.castSubtitleTracks[i].id === bar.castSubtitleId) {
                return bar.castSubtitleTracks[i].label || "Track " + (i + 1)
            }
        }
        return "Off"
    }

    function openCastMenu() {
        if (bar.torrentId < 0 || bar.backend === null) return
        bar.castError = ""
        bar.castWarning = ""
        if (!bar.castActive && !bar.castConnecting) bar.clearCastSelection()
        // Position the popup BEFORE opening so it doesn't briefly flash at
        // (0, 0) while the polling timer catches up on the first tick.
        castPopup.refreshBtnPos()
        castPopup.open()
        if (!bar.castActive && !bar.castBusy && !bar.castDiscovering) {
            bar.discoverCasts()
        }
    }

    function loadCastTracks() {
        if (bar.backend === null || bar.torrentId < 0 || bar.fileIdx < 0) return
        if (bar.castSelectedProtocol !== "chromecast"
                || bar.castSelectedLocation.length === 0
                || bar.castActive || bar.castConnecting) {
            return
        }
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
        bar.castAudioId = "auto"
        bar.castSubtitleId = "auto"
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
        bar.clearCastSelection()
        bar.castDiscovering = true
        bar.castBusy = false
        bar.castDevices = []
        bar.castError = ""
        bar.backend.discoverCastDevices()
    }

    function stopCastDiscovery() {
        if (!bar.castDiscovering) return
        bar.castDiscovering = false
        if (bar.backend !== null) bar.backend.stopCastDiscovery()
    }

    function startCast(location, name, protocol) {
        if (bar.backend === null || location.length === 0) return
        if (bar.castDiscovering) bar.stopCastDiscovery()
        const targetProtocol = String(protocol || "").toLowerCase()
                               || bar.castProtocolForLocation(location)
        const targetIsChromecast = targetProtocol === "chromecast"
        if (!targetIsChromecast) bar.clearCastSelection()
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
            subtitleTrack: targetIsChromecast ? bar.castSubtitleId : "off",
            audioTrack: targetIsChromecast ? bar.castAudioId : "auto"
        }))
    }

    function startManualCast() {
        const location = bar.castManualLocation.trim()
        if (location.length === 0) return
        bar.chooseCastDevice(location, "",
                             bar.castProtocolForLocation(location))
    }

    // Clears the one-off resume position once the file has loaded, so the
    // next episode starts from its own beginning.
    Timer {
        id: startReset
        interval: 400
        repeat: true
        onTriggered: {
            if (!bar.player || (bar.player.duration || 0) <= 0) return
            bar.player.setProperty("start", "none")
            stop()
        }
    }

    function finishCast(positionSecs, allowResume, message) {
        const resumeAt = (positionSecs > 0)
                        ? positionSecs
                        : (bar.castLastPosition > 0
                           ? bar.castLastPosition
                           : (positionSecs >= 0 ? positionSecs : 0))
        const shouldResume = allowResume && bar.castLocalStopped
        const url = bar.playingUrl

        bar.castBusy = false
        bar.castActive = false
        bar.castConnecting = false
        bar.clearCastSelection()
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
        if (castPopup.visible) castPopup.close()

        if (shouldResume && bar.player !== null && url.length > 0) {
            // Hand the renderer's clock back to libmpv in one loadfile so
            // there is no visible black flash at 00:00 first.
            // `start` is set as a property: passed inside `loadfile`,
            // mpv 0.38+ reads it as the playlist index and rejects the
            // whole command, leaving the player stopped.
            bar.player.setProperty("start",
                                   String(Math.max(0, resumeAt)))
            bar.player.command(["loadfile", url, "replace"])
            startReset.restart()
            const label = (message.length > 0 && message !== "Cast stopped")
                          ? message
                          : "Resumed at " + bar.fmt(resumeAt)
            bar.triggerOSD("play", label)
        } else {
            bar.triggerOSD("cast", message.length > 0 ? message : "Cast stopped")
        }
    }

    function stopCast(resume) {
        if (bar.backend === null
                || (!bar.castActive && !bar.castBusy && !bar.castConnecting))
            return
        if (bar.castActive && bar.castBusy) return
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
                    visible: bar.chapterList.length > 0 && !bar.castActive && !bar.loading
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

                        TextPillButton {
                            visible: bar.hasNextEpisode
                            label: "Next Ep"
                            tip: bar.nextEpisodeLabel.length > 0
                                 ? "Next episode \u00b7 " + bar.nextEpisodeLabel
                                 : "Next episode"
                            onClicked: bar.nextEpisode()
                        }
                    }
                }

                // Layout Spacer (pushes right-hand buttons to the right side)
                Item {
                    Layout.fillWidth: true
                }

                Rectangle {
                    visible: bar.chapterList.length > 0 && !bar.castActive && !bar.loading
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
                              : (bar.castBusy ? "Stopping…" : "Stop Casting")
                        color: stopCastMouse.containsMouse
                               ? Theme.healthRed : Theme.inkMuted
                        font.pixelSize: 10
                        font.bold: true
                    }

                    MouseArea {
                        id: stopCastMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        enabled: !bar.castBusy || bar.castConnecting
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
                    suppressHover: bar.castMenuOpen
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
        // Suppresses hover visuals and the tooltip while a modal popup is up.
        // The modal overlay swallows pointer moves, which can otherwise leave
        // MouseArea.containsMouse stuck true (and the tooltip on screen) until
        // the popup closes.
        property bool suppressHover: false
        signal clicked()

        readonly property bool hovered: sqMouse.containsMouse && !suppressHover

        width: 32
        height: 32
        radius: 10
        color: hovered
               ? Theme.glassFillHover : Theme.glassFillSubtle
        border.width: 1
        border.color: hovered ? Theme.accent : Theme.glassBorder

        Behavior on color { ColorAnimation { duration: 120 } }
        Behavior on border.color { ColorAnimation { duration: 120 } }

        PlayerIcon {
            anchors.centerIn: parent
            kind: sqBtn.icon
            color: sqBtn.hovered ? Theme.accent : Theme.ink
            width: 14
            height: 14
        }

        MouseArea {
            id: sqMouse
            anchors.fill: parent
            // Disabling hover tracking while suppressed forces containsMouse
            // to false; re-enabling on close lets Qt re-evaluate it from the
            // live pointer position instead of reviving a stale "hovered".
            hoverEnabled: !sqBtn.suppressHover
            cursorShape: Qt.PointingHandCursor
            onClicked: sqBtn.clicked()
        }

        ToolTip.visible: sqBtn.hovered && tip.length > 0
        ToolTip.text: tip
        ToolTip.delay: 500
    }
}