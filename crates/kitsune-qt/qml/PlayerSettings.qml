import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

Item {
    id: card

    property var player: null
    property bool open: false
    property string tab: "playback"
    // Current shortcut overrides, action -> key sequence, from the modal.
    property var shortcuts: ({})

    // Continue Watching: what to do when an episode has a saved position
    // ("ask" | "seek" | "fresh"), and how many seconds to rewind from it.
    property var subtitleStyle: ({})
    property var subStyle: SubtitleStyle.normalize(null)
    // A style edit made while an ASS track is active and Force theme is off
    // waits here until the warning popup decides whether to enable Force.
    property bool forceWarningOpen: false
    property bool forceWarned: false
    property var pendingSubStyle: null
    property bool pendingSubImmediate: false
    // Bumped whenever a style is applied or cancelled so sliders can resync
    // even when their value did not change (for example after Cancel).
    property int styleRevision: 0
    property string resumeBehavior: "ask"
    property int resumeRewind: 20
    // Whether the end-of-episode card advances to the next file on its own.
    property bool autoPlayNext: true
    // Whether Next Ep picks the release most like the one playing instead of
    // showing the normal next-episode release list.
    property bool autoPickSimilarNextRelease: true

    // Fullscreen HUD: show elapsed/total and current time at the corners
    // while the header and control bar are hidden.
    property bool fullscreenTimecode: false
    // Which pair the top-left pill shows: "elapsed", "remaining" or
    // "elapsed_remaining". Persisted through the modal's app settings.
    property string timecodeFormat: "elapsed"

    signal closeRequested()
    /// Emitted when the reader rebinds an action. An empty sequence clears the
    /// override so the action falls back to its default.
    signal shortcutChanged(string action, string sequence)
    /// Emitted when the reader changes the Continue Watching behaviour or the
    /// rewind delay from the in-player settings card.
    signal resumeChanged(string behavior, int rewind)
    signal autoPlayNextToggled(bool enabled)
    signal autoPickSimilarNextReleaseToggled(bool enabled)
    signal fullscreenTimecodeToggled(bool enabled)
    signal timecodeFormatSelected(string format)
    /// Emitted with a complete, normalised subtitle style whenever the Subs
    /// tab changes one of its controls. `immediate` asks the modal to flush
    /// the settings write now instead of waiting for the slider debounce.
    signal subtitleStyleEdited(var style, bool immediate)

    // The actions the reader can rebind, with their built-in defaults. Kept in
    // sync with the `sc(...)` calls in EpisodeWatchModal.
    readonly property var shortcutActions: [
        { "key": "playPause",   "label": "Play / Pause",     "def": "Space" },
        { "key": "seekBack",    "label": "Seek back 5s",      "def": "Left" },
        { "key": "seekForward", "label": "Seek forward 5s",   "def": "Right" },
        { "key": "volumeUp",    "label": "Volume up",         "def": "Up" },
        { "key": "volumeDown",  "label": "Volume down",       "def": "Down" },
        { "key": "mute",        "label": "Mute",              "def": "M" },
        { "key": "fullscreen",  "label": "Toggle fullscreen", "def": "F" },
        { "key": "skip",        "label": "Skip OP / ED",      "def": "S" }
    ]

    /// The current binding for an action, falling back to its default.
    function shortcutFor(key, def) {
        const v = card.shortcuts[key]
        return (v && v.length > 0) ? v : def
    }

    /// Turn a key event into a Qt `Shortcut` sequence string, e.g. "Ctrl+Left".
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

    // A full-height sheet on the right edge; the owner anchors it.
    width: 360

    onOpenChanged: {
        if (open) {
            card.seed()
        } else {
            card.forceWarningOpen = false
            card.pendingSubStyle = null
        }
    }
    onSubTrackChanged: card.forceWarned = false
    onForceWarningOpenChanged: {
        if (card.forceWarningOpen) {
            Qt.callLater(function () {
                if (card.forceWarningOpen && !forceWarningPopup.opened)
                    forceWarningPopup.open()
            })
        } else {
            forceWarningPopup.close()
        }
    }

    // Keep the editor in step with style updates from the modal: the startup
    // settings reply can land after the card opens, and another window can
    // save a style while this card is visible. Without this, editing one
    // control would merge onto the stale defaults and wipe customisations.
    Connections {
        target: card
        function onSubtitleStyleChanged() {
            card.subStyle = SubtitleStyle.normalize(card.subtitleStyle)
        }
    }

    property string aspect: "-1"
    property int videoRotation: 0
    property real zoom: 0
    property real panX: 0
    property real panY: 0
    property real brightness: 0
    property real contrast: 0
    property real saturation: 0
    property real gamma: 0
    property real audioDelay: 0
    property real subDelay: 0
    property int audioTrack: -1
    property int subTrack: -1
    property bool subVisible: true
    property int trackTick: 0
    // True when the selected subtitle is a native ASS/SSA track. With Force
    // theme off those tracks keep their release styling, so the editor warns
    // that the controls and preview describe the saved theme, not the screen.
    readonly property bool assSubtitleActive: {
        const tick = card.trackTick
        const sid = card.subTrack
        const codec = card.selectedSubtitleCodec()
        return codec === "ass" || codec === "ssa"
    }

    function num(name, fallback) {
        if (card.player === null) return fallback
        const v = card.player.getProperty(name)
        if (v === undefined || v === null || v === "") return fallback
        const n = Number(v)
        return isFinite(n) ? n : fallback
    }

    function str(name, fallback) {
        if (card.player === null) return fallback
        const v = card.player.getProperty(name)
        if (v === undefined || v === null || v === "") return fallback
        return String(v)
    }

    function seed() {
        card.forceWarned = false
        card.forceWarningOpen = false
        card.pendingSubStyle = null
        card.subStyle = SubtitleStyle.normalize(card.subtitleStyle)
        card.aspect = card.str("video-aspect-override", "-1")
        card.videoRotation = Math.round(card.num("video-rotate", 0))
        card.zoom = card.num("video-zoom", 0)
        card.panX = card.num("video-pan-x", 0)
        card.panY = card.num("video-pan-y", 0)
        card.brightness = card.num("brightness", 0)
        card.contrast = card.num("contrast", 0)
        card.saturation = card.num("saturation", 0)
        card.gamma = card.num("gamma", 0)
        card.audioDelay = card.num("audio-delay", 0)
        card.subDelay = card.num("sub-delay", 0)
        card.audioTrack = Math.round(card.num("aid", -1))
        card.subTrack = Math.round(card.num("sid", -1))
        card.subVisible = card.str("sub-visibility", "yes") !== "no"
        card.trackTick++
    }

    function subPatch(patch, immediate) {
        const next = SubtitleStyle.normalize(
            Object.assign({}, card.subStyle, patch))
        const togglingForce = Object.prototype.hasOwnProperty.call(
            patch, "forceAss")
        if (togglingForce) {
            // Toggling Force is an explicit choice, and turning it back off
            // should re-arm the warning on the next style edit.
            card.forceWarned = false
            card.forceWarningOpen = false
            card.pendingSubStyle = null
            card.applySubtitleStyleNow(next, immediate === true)
            return
        }
        if (card.assSubtitleActive && !card.subStyle.forceAss
                && !card.forceWarned) {
            card.pendingSubStyle = next
            card.pendingSubImmediate = immediate === true
            if (card.forceWarningOpen) {
                // A previous open attempt may have been swallowed by another
                // modal popup; make sure the warning still comes up.
                Qt.callLater(function () {
                    if (card.forceWarningOpen && !forceWarningPopup.opened)
                        forceWarningPopup.open()
                })
            } else {
                card.forceWarningOpen = true
            }
            return
        }
        card.applySubtitleStyleNow(next, immediate === true)
    }

    function resetSubtitleStyle() {
        const next = SubtitleStyle.normalize(null)
        if (card.assSubtitleActive && !card.subStyle.forceAss
                && !card.forceWarned) {
            card.pendingSubStyle = next
            card.pendingSubImmediate = true
            card.forceWarningOpen = true
            return
        }
        card.applySubtitleStyleNow(next, true)
    }

    function applySubtitleStyleNow(style, immediate) {
        card.pendingSubStyle = null
        card.subStyle = SubtitleStyle.normalize(style)
        card.styleRevision++
        card.syncStyleSwitches()
        card.subtitleStyleEdited(card.subStyle, immediate === true)
    }

    function applyPendingSubtitleStyle(enableForce) {
        if (card.pendingSubStyle === null
                || card.pendingSubStyle === undefined) {
            card.forceWarningOpen = false
            return
        }
        const next = SubtitleStyle.normalize(card.pendingSubStyle)
        if (enableForce) next.forceAss = true
        const immediate = enableForce ? true : card.pendingSubImmediate
        // "Apply without forcing" suppresses repeat popups for this session.
        // Enabling Force should not suppress the warning after Force is later
        // turned back off.
        card.forceWarned = !enableForce
        card.forceWarningOpen = false
        card.applySubtitleStyleNow(next, immediate)
    }

    function cancelPendingSubtitleStyle() {
        card.pendingSubStyle = null
        card.forceWarningOpen = false
        card.styleRevision++
        card.syncStyleSwitches()
        fontField.text = card.subStyle.fontFamily
    }

    function syncStyleSwitches() {
        if (boldSwitch.checked !== card.subStyle.bold)
            boldSwitch.checked = card.subStyle.bold
        if (italicSwitch.checked !== card.subStyle.italic)
            italicSwitch.checked = card.subStyle.italic
        if (boxEnabledSwitch.checked !== card.subStyle.boxEnabled)
            boxEnabledSwitch.checked = card.subStyle.boxEnabled
    }

    function setSubtitleFont(value) {
        const font = String(value || "").trim()
        if (font.length === 0) return
        card.subPatch({ "fontFamily": font }, true)
    }

    function rate() { return card.player !== null ? card.player.speed : 1 }
    function hwdec() {
        if (card.player === null) return "auto"
        const v = card.player.getProperty("hwdec")
        return (v === undefined || v === null || v === "") ? "auto" : String(v)
    }

    function tracks(kind) {
        if (card.player === null) return []
        const count = card.num("track-list/count", 0)
        const out = []
        for (let i = 0; i < count; i++) {
            if (card.str("track-list/" + i + "/type", "") !== kind) continue
            out.push({
                "id": card.num("track-list/" + i + "/id", 0),
                "lang": card.str("track-list/" + i + "/lang", ""),
                "title": card.str("track-list/" + i + "/title", ""),
                "selected": card.player.getProperty("track-list/" + i + "/selected") === true
            })
        }
        return out
    }

    function selectedSubtitleCodec() {
        if (card.player === null) return ""
        const count = card.num("track-list/count", 0)
        let selected = ""
        for (let i = 0; i < count; i++) {
            if (card.str("track-list/" + i + "/type", "") !== "sub") continue
            const id = card.num("track-list/" + i + "/id", 0)
            const codec = card.str("track-list/" + i + "/codec", "").toLowerCase()
            if (id > 0 && id === card.subTrack) return codec
            if (selected.length === 0
                    && card.player.getProperty("track-list/" + i + "/selected") === true) {
                selected = codec
            }
        }
        return selected
    }

    function trackLabel(t) {
        const parts = []
        if (t.lang) parts.push(t.lang)
        if (t.title) parts.push(t.title)
        if (parts.length === 0) parts.push("Track " + t.id)
        return parts.join(" · ")
    }

    function resetPicture() {
        card.zoom = 0; card.panX = 0; card.panY = 0
        card.videoRotation = 0; card.aspect = "-1"
        card.brightness = 0; card.contrast = 0; card.saturation = 0; card.gamma = 0

        if (card.player === null) return
        const p = card.player
        p.setProperty("video-zoom", "0")
        p.setProperty("video-pan-x", "0")
        p.setProperty("video-pan-y", "0")
        p.setProperty("video-rotate", "0")
        p.setProperty("video-aspect-override", "-1")
        p.setProperty("brightness", "0")
        p.setProperty("contrast", "0")
        p.setProperty("saturation", "0")
        p.setProperty("gamma", "0")
    }

    // Wheel scrolling with a rubber-band overscroll at the top/bottom. The
    // wheel event is consumed so it cannot reach the player underneath.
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

    Timer {
        id: overscrollSettle
        interval: 120
        repeat: false
        property var view: null
        onTriggered: if (view && view.returnToBounds) view.returnToBounds()
    }

    Item {
        anchors.fill: parent

        Rectangle {
            anchors.fill: parent
            anchors.leftMargin: -90
            gradient: Gradient {
                orientation: Gradient.Horizontal
                GradientStop { position: 0.0; color: "#00000000" }
                GradientStop { position: 0.12; color: "#b3000000" }
                GradientStop { position: 0.26; color: "#f6050508" }
                GradientStop { position: 1.0; color: "#fc050508" }
            }
        }

        // Absorbs clicks inside the settings card so they don't trigger the dismiss backdrop
        MouseArea {
            anchors.fill: parent
            onClicked: {}
        }

        ColumnLayout {
            anchors.fill: parent
            anchors.margins: 16
            spacing: 12

            RowLayout {
                Layout.fillWidth: true

                Text {
                    Layout.fillWidth: true
                    text: "Player settings"
                    color: Theme.onArtwork
                    font.pixelSize: 14
                    font.bold: true
                }
                Rectangle {
                    width: 30; height: 30; radius: 15
                    color: closeMouse.containsMouse ? Theme.playerHover : "transparent"
                    PlayerIcon {
                        anchors.centerIn: parent
                        kind: "close"
                        color: Theme.onArtwork
                        width: 12; height: 12
                    }
                    MouseArea {
                        id: closeMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: {
                            card.open = false
                            card.closeRequested()
                        }
                    }
                }
            }

            RowLayout {
                Layout.fillWidth: true
                spacing: 4

                Repeater {
                    model: [
                        { "value": "playback", "label": "Playback" },
                        { "value": "video", "label": "Video" },
                        { "value": "audio", "label": "Audio" },
                        { "value": "subtitles", "label": "Subs" },
                        { "value": "resume", "label": "Resume" },
                        { "value": "shortcuts", "label": "Keys" }
                    ]
                    delegate: Rectangle {
                        required property var modelData
                        readonly property bool active: card.tab === modelData.value
                        Layout.fillWidth: true
                        height: 30
                        color: "transparent"

                        Rectangle {
                            anchors.bottom: parent.bottom
                            anchors.horizontalCenter: parent.horizontalCenter
                            width: parent.width - 8
                            height: 2
                            radius: 1
                            color: parent.active ? Theme.accent : Theme.playerLine
                        }
                        Text {
                            anchors.centerIn: parent
                            text: modelData.label
                            color: active ? Theme.onArtwork : Theme.onArtworkMuted
                            font.pixelSize: 11
                            font.bold: active
                        }
                        MouseArea {
                            anchors.fill: parent
                            cursorShape: Qt.PointingHandCursor
                            onClicked: card.tab = modelData.value
                        }
                    }
                }
            }

            // Pinned above the scrolling controls so the preview stays
            // visible while tweaking options further down the Subs tab.
            SubtitlePreview {
                Layout.fillWidth: true
                visible: card.tab === "subtitles"
                style: card.subStyle
            }

            // Pinned rather than tucked inside the scrolling style controls:
            // it explains why edits do not change the video, so it must be
            // visible before the user starts tweaking.
            Rectangle {
                visible: card.tab === "subtitles"
                         && card.assSubtitleActive && !card.subStyle.forceAss
                Layout.fillWidth: true
                implicitHeight: releaseStyleNote.implicitHeight + 16
                radius: 8
                color: Theme.playerFill
                border.width: 1
                border.color: Theme.accent

                Text {
                    id: releaseStyleNote
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.leftMargin: 9
                    anchors.rightMargin: 9
                    text: "Release styling is active for this ASS subtitle. "
                          + "Turn on Force theme below to apply your theme."
                    color: Theme.onArtwork
                    font.pixelSize: 10
                    wrapMode: Text.WordWrap
                }
            }

            Flickable {
                id: tabScroll
                Layout.fillWidth: true
                Layout.fillHeight: true
                contentWidth: width
                contentHeight: {
                    if (card.tab === "playback") return playbackBody.implicitHeight
                    if (card.tab === "video") return videoBody.implicitHeight
                    if (card.tab === "audio") return audioBody.implicitHeight
                    if (card.tab === "subtitles") return subtitlesBody.implicitHeight
                    if (card.tab === "resume") return resumeBody.implicitHeight
                    if (card.tab === "shortcuts") return shortcutsBody.implicitHeight
                    return 0
                }
                clip: true
                boundsBehavior: Flickable.DragAndOvershootBounds

                WheelHandler {
                    acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
                    blocking: true
                    onWheel: function (wheel) {
                        card.scrollWithOverscroll(tabScroll, wheel)
                    }
                }

                Connections {
                    target: card
                    function onTabChanged() {
                        overscrollSettle.stop()
                        tabScroll.contentY = 0
                    }
                }

                ColumnLayout {
                    id: playbackBody
                    width: parent.width
                    spacing: 14
                    visible: card.tab === "playback"

                    RowLayout {
                        Layout.fillWidth: true
                        SettingLabel {
                            text: "Show timecode overlay"
                            Layout.fillWidth: true
                        }
                        ThemedSwitch {
                            checked: card.fullscreenTimecode
                            onToggled: card.fullscreenTimecodeToggled(checked)
                        }
                    }
 
                    Text {
                        Layout.fillWidth: true
                        text: "Show a timecode on the top left and the wall clock on the "
                              + "top right while the controls are hidden, the pointer is "
                              + "over a player bar, or these settings are open. "
                              + "Right-click the video to open them."
                        color: Theme.onArtworkFaint
                        font.pixelSize: 10
                        wrapMode: Text.WordWrap
                    }

                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: 8
                        SettingLabel { text: "Timecode format" }
                        Flow {
                            Layout.fillWidth: true
                            Layout.preferredHeight: childrenRect.height
                            spacing: 6
                            Repeater {
                                model: [
                                    { "value": "elapsed", "label": "Elapsed / total" },
                                    { "value": "remaining", "label": "Remaining / total" },
                                    { "value": "elapsed_remaining", "label": "Elapsed / remaining" }
                                ]
                                delegate: GlassChip {
                                    required property var modelData
                                    text: modelData.label
                                    active: card.timecodeFormat === modelData.value
                                    onClicked: card.timecodeFormatSelected(modelData.value)
                                }
                            }
                        }
                    }

                    Rectangle { Layout.fillWidth: true; height: 1; color: Theme.playerLine }

                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: 8
                        SettingLabel { text: "Playback speed" }
                        Flow {
                            Layout.fillWidth: true
                            Layout.preferredHeight: childrenRect.height
                            spacing: 6
                            Repeater {
                                model: ["0.25", "0.5", "0.75", "1", "1.25", "1.5", "1.75", "2", "3"]
                                delegate: GlassChip {
                                    required property string modelData
                                    text: modelData + "×"
                                    active: String(card.rate()) === modelData
                                    onClicked: if (card.player) card.player.setProperty("speed", modelData)
                                }
                            }
                        }
                    }

                    Rectangle { Layout.fillWidth: true; height: 1; color: Theme.playerLine }

                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: 8
                        SettingLabel { text: "Hardware decoding" }
                        Text {
                            Layout.fillWidth: true
                            text: "Applies to the next file loaded."
                            color: Theme.onArtworkFaint
                            font.pixelSize: 10
                            wrapMode: Text.WordWrap
                        }
                        Flow {
                            Layout.fillWidth: true
                            Layout.preferredHeight: childrenRect.height
                            spacing: 6
                            Repeater {
                                model: [
                                    { "value": "auto", "label": "Auto" },
                                    { "value": "auto-safe", "label": "Auto (safe)" },
                                    { "value": "nvdec", "label": "NVDEC" },
                                    { "value": "vaapi", "label": "VAAPI" },
                                    { "value": "d3d11va", "label": "D3D11VA" },
                                    { "value": "no", "label": "Off" }
                                ]
                                delegate: GlassChip {
                                    required property var modelData
                                    text: modelData.label
                                    active: card.hwdec() === modelData.value
                                    onClicked: if (card.player) card.player.setProperty("hwdec", modelData.value)
                                }
                            }
                        }
                    }

                    Rectangle { Layout.fillWidth: true; height: 1; color: Theme.playerLine }

                    RowLayout {
                        Layout.fillWidth: true
                        GlassButton {
                            label: "Reset picture"
                            onClicked: card.resetPicture()
                        }
                        Item { Layout.fillWidth: true }
                    }
                }

                ColumnLayout {
                    id: videoBody
                    width: parent.width
                    spacing: 12
                    visible: card.tab === "video"

                    SettingLabel { text: "Aspect ratio" }
                    Flow {
                        Layout.fillWidth: true
                        Layout.preferredHeight: childrenRect.height
                        spacing: 6
                        Repeater {
                            model: [
                                { "value": "-1", "label": "Original" },
                                { "value": "16:9", "label": "16:9" },
                                { "value": "4:3", "label": "4:3" },
                                { "value": "21:9", "label": "21:9" },
                                { "value": "2.35:1", "label": "2.35:1" },
                                { "value": "1:1", "label": "1:1" }
                            ]
                            delegate: GlassChip {
                                required property var modelData
                                text: modelData.label
                                active: card.aspect === modelData.value
                                onClicked: {
                                    card.aspect = modelData.value
                                    if (card.player) card.player.setProperty("video-aspect-override", modelData.value)
                                }
                            }
                        }
                    }

                    SettingLabel { text: "Rotation" }
                    Flow {
                        Layout.fillWidth: true
                        Layout.preferredHeight: childrenRect.height
                        spacing: 6
                        Repeater {
                            model: [0, 90, 180, 270]
                            delegate: GlassChip {
                                required property int modelData
                                text: modelData + "°"
                                active: card.videoRotation === modelData
                                onClicked: {
                                    card.videoRotation = modelData
                                    if (card.player) card.player.setProperty("video-rotate", String(modelData))
                                }
                            }
                        }
                    }

                    LabeledSlider {
                        label: "Zoom"; from: -1; to: 3; step: 0.05
                        value: card.zoom; suffix: "×"
                        onMoved: function (v) {
                            card.zoom = v
                            if (card.player) card.player.setProperty("video-zoom", String(v))
                        }
                    }
                    LabeledSlider {
                        label: "Pan X"; from: -1; to: 1; step: 0.05
                        value: card.panX
                        onMoved: function (v) {
                            card.panX = v
                            if (card.player) card.player.setProperty("video-pan-x", String(v))
                        }
                    }
                    LabeledSlider {
                        label: "Pan Y"; from: -1; to: 1; step: 0.05
                        value: card.panY
                        onMoved: function (v) {
                            card.panY = v
                            if (card.player) card.player.setProperty("video-pan-y", String(v))
                        }
                    }

                    Rectangle { Layout.fillWidth: true; height: 1; color: Theme.playerLine }
                    SettingLabel { text: "Colour equalizer" }

                    LabeledSlider {
                        label: "Brightness"; from: -100; to: 100; step: 1
                        value: card.brightness
                        onMoved: function (v) {
                            card.brightness = v
                            if (card.player) card.player.setProperty("brightness", String(Math.round(v)))
                        }
                    }
                    LabeledSlider {
                        label: "Contrast"; from: -100; to: 100; step: 1
                        value: card.contrast
                        onMoved: function (v) {
                            card.contrast = v
                            if (card.player) card.player.setProperty("contrast", String(Math.round(v)))
                        }
                    }
                    LabeledSlider {
                        label: "Saturation"; from: -100; to: 100; step: 1
                        value: card.saturation
                        onMoved: function (v) {
                            card.saturation = v
                            if (card.player) card.player.setProperty("saturation", String(Math.round(v)))
                        }
                    }
                    LabeledSlider {
                        label: "Gamma"; from: -100; to: 100; step: 1
                        value: card.gamma
                        onMoved: function (v) {
                            card.gamma = v
                            if (card.player) card.player.setProperty("gamma", String(Math.round(v)))
                        }
                    }
                }

                ColumnLayout {
                    id: audioBody
                    width: parent.width
                    spacing: 12
                    visible: card.tab === "audio"

                    SettingLabel { text: "Audio track" }
                    TrackList { kind: "audio" }

                    Rectangle { Layout.fillWidth: true; height: 1; color: Theme.playerLine }

                    LabeledSlider {
                        label: "Audio delay"; from: -10; to: 10; step: 0.05
                        value: card.audioDelay; suffix: " s"
                        onMoved: function (v) {
                            card.audioDelay = v
                            if (card.player) card.player.setProperty("audio-delay", String(v))
                        }
                    }
                }

                ColumnLayout {
                    id: subtitlesBody
                    width: parent.width
                    spacing: 12
                    visible: card.tab === "subtitles"

                    RowLayout {
                        Layout.fillWidth: true
                        SettingLabel { text: "Show subtitles"; Layout.fillWidth: true }
                        ThemedSwitch {
                            checked: card.subVisible
                            onToggled: {
                                card.subVisible = checked
                                if (card.player) card.player.setProperty("sub-visibility", checked)
                            }
                        }
                    }

                    SettingLabel { text: "Subtitle track" }
                    TrackList { kind: "sub" }

                    Rectangle { Layout.fillWidth: true; height: 1; color: Theme.playerLine }

                    LabeledSlider {
                        label: "Subtitle delay"; from: -10; to: 10; step: 0.05
                        value: card.subDelay; suffix: " s"
                        onMoved: function (v) {
                            card.subDelay = v
                            if (card.player) card.player.setProperty("sub-delay", String(v))
                        }
                    }

                    Rectangle { Layout.fillWidth: true; height: 1; color: Theme.playerLine }

                    SettingLabel { text: "Text" }
                    Flow {
                        Layout.fillWidth: true
                        Layout.preferredHeight: childrenRect.height
                        spacing: 6
                        Repeater {
                            model: SubtitleStyle.fontChoices
                            delegate: GlassChip {
                                required property var modelData
                                text: modelData.label
                                active: card.subStyle.fontFamily.toLowerCase()
                                    === modelData.value.toLowerCase()
                                onClicked: card.setSubtitleFont(modelData.value)
                            }
                        }
                    }
                    TextField {
                        id: fontField
                        Layout.fillWidth: true
                        placeholderText: "Font family"
                        color: Theme.onArtwork
                        placeholderTextColor: Theme.onArtworkFaint
                        font.pixelSize: 12
                        selectByMouse: true
                        background: Rectangle {
                            radius: 8; color: Theme.playerFill
                            border.width: fontField.activeFocus ? 1 : 0
                            border.color: Theme.accent
                        }
                        Binding on text {
                            when: !fontField.activeFocus
                            value: card.subStyle.fontFamily
                            restoreMode: Binding.RestoreNone
                        }
                        onEditingFinished: card.setSubtitleFont(text)
                    }

                    LabeledSlider {
                        label: "Size"; from: 0.5; to: 3; step: 0.1
                        value: card.subStyle.scale; suffix: "×"
                        onMoved: function (v) { card.subPatch({ "scale": v }, false) }
                    }
                    RowLayout {
                        Layout.fillWidth: true
                        spacing: 12
                        SettingLabel { text: "Bold"; Layout.fillWidth: true }
                        ThemedSwitch {
                            id: boldSwitch
                            checked: card.subStyle.bold
                            onToggled: card.subPatch({ "bold": checked }, true)
                        }
                        SettingLabel { text: "Italic" }
                        ThemedSwitch {
                            id: italicSwitch
                            checked: card.subStyle.italic
                            onToggled: card.subPatch({ "italic": checked }, true)
                        }
                    }
                    LabeledSlider {
                        label: "Letter spacing"; from: -2; to: 6; step: 0.2
                        value: card.subStyle.spacing; suffix: " px"
                        onMoved: function (v) { card.subPatch({ "spacing": v }, false) }
                    }
                    LabeledSlider {
                        label: "Text opacity"; from: 0.1; to: 1; step: 0.05
                        value: card.subStyle.opacity
                        onMoved: function (v) { card.subPatch({ "opacity": v }, false) }
                    }

                    SettingLabel { text: "Text colour" }
                    ColorSwatchRow {
                        value: card.subStyle.color
                        colors: SubtitleStyle.textColors
                        onPicked: function (c) { card.subPatch({ "color": c }, true) }
                    }

                    Rectangle { Layout.fillWidth: true; height: 1; color: Theme.playerLine }

                    SettingLabel { text: "Outline and shadow" }
                    LabeledSlider {
                        label: "Outline thickness"; from: 0; to: 6; step: 0.1
                        value: card.subStyle.outlineSize; suffix: " px"
                        onMoved: function (v) { card.subPatch({ "outlineSize": v }, false) }
                    }
                    SettingLabel { text: "Outline colour" }
                    ColorSwatchRow {
                        value: card.subStyle.outlineColor
                        colors: SubtitleStyle.borderColors
                        onPicked: function (c) { card.subPatch({ "outlineColor": c }, true) }
                    }
                    LabeledSlider {
                        label: card.subStyle.boxEnabled ? "Box padding" : "Shadow size"
                        from: 0; to: 8; step: 0.5
                        value: card.subStyle.shadowSize; suffix: " px"
                        onMoved: function (v) { card.subPatch({ "shadowSize": v }, false) }
                    }
                    SettingLabel {
                        text: card.subStyle.boxEnabled ? "Box colour" : "Shadow colour"
                    }
                    ColorSwatchRow {
                        value: card.subStyle.shadowColor
                        colors: SubtitleStyle.borderColors
                        onPicked: function (c) { card.subPatch({ "shadowColor": c }, true) }
                    }
                    RowLayout {
                        Layout.fillWidth: true
                        SettingLabel {
                            text: "Background box"
                            Layout.fillWidth: true
                        }
                        ThemedSwitch {
                            id: boxEnabledSwitch
                            checked: card.subStyle.boxEnabled
                            onToggled: card.subPatch({ "boxEnabled": checked }, true)
                        }
                    }
                    LabeledSlider {
                        visible: card.subStyle.boxEnabled
                        label: "Box opacity"; from: 0; to: 1; step: 0.05
                        value: card.subStyle.boxOpacity
                        onMoved: function (v) { card.subPatch({ "boxOpacity": v }, false) }
                    }

                    Rectangle { Layout.fillWidth: true; height: 1; color: Theme.playerLine }

                    SettingLabel { text: "Position" }
                    Flow {
                        Layout.fillWidth: true
                        Layout.preferredHeight: childrenRect.height
                        spacing: 6
                        Repeater {
                            model: [
                                { "value": "bottom", "label": "Bottom" },
                                { "value": "lower", "label": "Lower" },
                                { "value": "middle", "label": "Middle" },
                                { "value": "top", "label": "Top" }
                            ]
                            delegate: GlassChip {
                                required property var modelData
                                text: modelData.label
                                active: card.subStyle.position === modelData.value
                                onClicked: card.subPatch({ "position": modelData.value }, true)
                            }
                        }
                    }
                    LabeledSlider {
                        label: "Vertical offset"; from: -30; to: 30; step: 1
                        value: card.subStyle.positionOffset; suffix: "%"
                        onMoved: function (v) { card.subPatch({ "positionOffset": v }, false) }
                    }
                    Text {
                        Layout.fillWidth: true
                        text: "Negative lowers the subtitles, positive raises them."
                        color: Theme.onArtworkFaint
                        font.pixelSize: 10
                        wrapMode: Text.WordWrap
                    }
                    SettingLabel { text: "Horizontal alignment" }
                    Flow {
                        Layout.fillWidth: true
                        Layout.preferredHeight: childrenRect.height
                        spacing: 6
                        Repeater {
                            model: [
                                { "value": "left", "label": "Left" },
                                { "value": "center", "label": "Center" },
                                { "value": "right", "label": "Right" }
                            ]
                            delegate: GlassChip {
                                required property var modelData
                                text: modelData.label
                                active: card.subStyle.alignX === modelData.value
                                onClicked: card.subPatch({ "alignX": modelData.value }, true)
                            }
                        }
                    }
                    LabeledSlider {
                        label: "Horizontal margin"; from: 0; to: 100; step: 1
                        value: card.subStyle.marginX; suffix: " px"
                        onMoved: function (v) { card.subPatch({ "marginX": v }, false) }
                    }

                    Rectangle { Layout.fillWidth: true; height: 1; color: Theme.playerLine }

                    RowLayout {
                        Layout.fillWidth: true
                        SettingLabel {
                            text: "Force theme on styled subtitles"
                            Layout.fillWidth: true
                        }
                        ThemedSwitch {
                            checked: card.subStyle.forceAss
                            onToggled: card.subPatch({ "forceAss": checked }, true)
                        }
                    }
                    Text {
                        Layout.fillWidth: true
                        text: "Applies your font and colours to embedded ASS styles too. "
                              + "Off keeps the release's own typesetting, signs and "
                              + "positioning; forcing it can change how those look."
                        color: Theme.onArtworkFaint
                        font.pixelSize: 10
                        wrapMode: Text.WordWrap
                    }

                    RowLayout {
                        Layout.fillWidth: true
                        GlassButton {
                            label: "Reset style"
                            onClicked: card.resetSubtitleStyle()
                        }
                        Item { Layout.fillWidth: true }
                    }
                }

                // Continue Watching: what to do when the episode has a saved
                // position, and how far to rewind from it. Mirrors the section
                // in the general Settings popup; edits here write straight to
                // settings through the modal's resumeChanged handler.
                ColumnLayout {
                    id: resumeBody
                    width: parent.width
                    spacing: 12
                    visible: card.tab === "resume"

                    SettingLabel { text: "When an episode has a saved position" }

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
                            readonly property bool active: card.resumeBehavior === modelData.value
                            color: active ? Theme.playerSelected
                                : (resumeMouse.containsMouse ? Theme.playerHover : Theme.playerFill)

                            Text {
                                anchors.centerIn: parent
                                text: modelData.label
                                color: active ? "white" : Theme.onArtworkMuted
                                font.pixelSize: 11
                                font.bold: active
                            }
                            MouseArea {
                                id: resumeMouse
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: card.resumeChanged(modelData.value, card.resumeRewind)
                            }
                        }
                    }

                    Rectangle { Layout.fillWidth: true; height: 1; color: Theme.playerLine }

                    RowLayout {
                        Layout.fillWidth: true
                        SettingLabel { text: "Rewind before resuming"; Layout.fillWidth: true }
                        TextField {
                            id: rewindField
                            Layout.preferredWidth: 70
                            text: String(card.resumeRewind)
                            color: Theme.onArtwork
                            font.pixelSize: 12
                            horizontalAlignment: TextInput.AlignHCenter
                            validator: IntValidator { bottom: 0; top: 3600 }
                            background: Rectangle {
                                radius: 8; color: Theme.playerFill
                                border.width: rewindField.activeFocus ? 1 : 0
                                border.color: Theme.accent
                            }
                            onEditingFinished: {
                                const n = parseInt(text, 10)
                                const v = isFinite(n) && n >= 0 ? n : 0
                                text = String(v)
                                card.resumeChanged(card.resumeBehavior, v)
                            }
                        }
                        Text {
                            text: "seconds"
                            color: Theme.onArtworkMuted
                            font.pixelSize: 11
                        }
                    }

                    Text {
                        Layout.fillWidth: true
                        text: "The player starts this many seconds before the saved spot, so you get a run-up into the scene."
                        color: Theme.onArtworkFaint
                        font.pixelSize: 10
                        wrapMode: Text.WordWrap
                    }

                    Rectangle { Layout.fillWidth: true; height: 1; color: Theme.playerLine }

                    RowLayout {
                        Layout.fillWidth: true
                        SettingLabel {
                            text: "Auto-play next episode"
                            Layout.fillWidth: true
                        }
                        ThemedSwitch {
                            checked: card.autoPlayNext
                            onToggled: card.autoPlayNextToggled(checked)
                        }
                    }

                    Text {
                        Layout.fillWidth: true
                        text: "Shows the next-episode card near the end and moves on by itself when its countdown finishes. Turn off to keep the card for a manual Continue or Cancel."
                        color: Theme.onArtworkFaint
                        font.pixelSize: 10
                        wrapMode: Text.WordWrap
                    }

                    Rectangle { Layout.fillWidth: true; height: 1; color: Theme.playerLine }

                    RowLayout {
                        Layout.fillWidth: true
                        SettingLabel {
                            text: "Keep the same release for next episode"
                            Layout.fillWidth: true
                        }
                        ThemedSwitch {
                            checked: card.autoPickSimilarNextRelease
                            onToggled: card.autoPickSimilarNextReleaseToggled(checked)
                        }
                    }

                    Text {
                        Layout.fillWidth: true
                        text: "Next Ep searches for the next episode in the background and picks the release that best matches the one playing (group, quality, audio, codecs and subtitles). Turn off to always show the release list. If no close match is found, the list is shown either way."
                        color: Theme.onArtworkFaint
                        font.pixelSize: 10
                        wrapMode: Text.WordWrap
                    }
                }

                ColumnLayout {
                    id: shortcutsBody
                    width: parent.width
                    spacing: 8
                    visible: card.tab === "shortcuts"

                    Text {
                        Layout.fillWidth: true
                        text: "Click a key field, then press the key you want. Esc clears back to the default."
                        color: Theme.onArtworkMuted
                        font.pixelSize: 10
                        wrapMode: Text.WordWrap
                    }

                    Repeater {
                        model: card.shortcutActions
                        delegate: RowLayout {
                            required property var modelData
                            Layout.fillWidth: true
                            spacing: 8

                            Text {
                                Layout.fillWidth: true
                                text: modelData.label
                                color: Theme.onArtwork
                                font.pixelSize: 11
                            }

                            TextField {
                                id: scField
                                Layout.preferredWidth: 110
                                readOnly: true
                                horizontalAlignment: TextInput.AlignHCenter
                                color: activeFocus ? Theme.accent : Theme.onArtwork
                                text: activeFocus
                                    ? "Press a key…"
                                    : card.shortcutFor(modelData.key, modelData.def)
                                font.pixelSize: 11
                                font.family: "monospace"
                                background: Rectangle {
                                    radius: 8
                                    color: Theme.playerFill
                                    border.width: scField.activeFocus ? 1 : 0
                                    border.color: Theme.accent
                                }

                                Keys.onPressed: (event) => {
                                    if (event.key === Qt.Key_Escape) {
                                        card.shortcutChanged(modelData.key, "")
                                        focus = false
                                        event.accepted = true
                                        return
                                    }
                                    if (event.key === Qt.Key_Shift || event.key === Qt.Key_Control
                                            || event.key === Qt.Key_Alt || event.key === Qt.Key_Meta) {
                                        event.accepted = true
                                        return
                                    }
                                    const seq = card.sequenceFromEvent(event)
                                    if (seq.length > 0)
                                        card.shortcutChanged(modelData.key, seq)
                                    focus = false
                                    event.accepted = true
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    Popup {
        id: forceWarningPopup
        parent: Overlay.overlay
        anchors.centerIn: parent
        width: Math.min(450, parent ? parent.width - 40 : 450)
        height: forceWarningColumn.implicitHeight + 36
        modal: true
        focus: true
        padding: 18
        closePolicy: Popup.CloseOnEscape | Popup.CloseOnPressOutside
        onClosed: if (card.forceWarningOpen) card.cancelPendingSubtitleStyle()

        background: Rectangle {
            radius: 14
            color: Theme.playerPanel
            border.width: 1
            border.color: Theme.playerLine
        }

        contentItem: ColumnLayout {
            id: forceWarningColumn
            spacing: 12

            Text {
                Layout.fillWidth: true
                text: "Force theme is off"
                color: Theme.onArtwork
                font.pixelSize: 15
                font.bold: true
            }
            Text {
                Layout.fillWidth: true
                text: "This ASS subtitle is using its own release styling. "
                      + "Your change will only appear in the preview and saved "
                      + "theme unless Force theme is enabled."
                color: Theme.onArtworkMuted
                font.pixelSize: 11
                wrapMode: Text.WordWrap
            }
            RowLayout {
                Layout.fillWidth: true
                spacing: 8

                GlassButton {
                    label: "Cancel"
                    onClicked: card.cancelPendingSubtitleStyle()
                }
                Item { Layout.fillWidth: true }
                GlassButton {
                    label: "Apply without forcing"
                    onClicked: card.applyPendingSubtitleStyle(false)
                }
                Rectangle {
                    width: forceLabel.implicitWidth + 22
                    height: 30
                    radius: 9
                    color: forceMouse.containsMouse ? Theme.accentHover : Theme.accent
                    Text {
                        id: forceLabel
                        anchors.centerIn: parent
                        text: "Enable Force theme & apply"
                        color: "white"
                        font.pixelSize: 11
                        font.bold: true
                    }
                    MouseArea {
                        id: forceMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: card.applyPendingSubtitleStyle(true)
                    }
                }
            }
        }
    }

    component ColorSwatchRow: Flow {
        id: swatches
        property string value: "#FFFFFF"
        property var colors: []
        signal picked(string color)

        spacing: 6
        Layout.fillWidth: true
        Layout.preferredHeight: 24

        Repeater {
            model: swatches.colors
            delegate: Rectangle {
                required property string modelData
                readonly property bool active:
                    swatches.value.toUpperCase() === modelData.toUpperCase()
                width: 24; height: 24; radius: 12
                color: modelData
                border.width: active ? 2 : 1
                border.color: active ? Theme.accent : Theme.playerLine
                MouseArea {
                    anchors.fill: parent
                    cursorShape: Qt.PointingHandCursor
                    onClicked: swatches.picked(modelData)
                }
            }
        }

        // ---- Custom colour button: a tiny hue wheel with a "+" --------
        Rectangle {
            width: 24; height: 24; radius: 12
            color: "transparent"
            border.width: 1
            border.color: customMouse.containsMouse ? Theme.accent : Theme.playerLine

            Canvas {
                anchors.fill: parent
                onPaint: {
                    const ctx = getContext("2d")
                    const cx = width / 2
                    const cy = height / 2
                    const outerR = Math.min(width, height) / 2 - 1
                    const innerR = outerR - 4

                    // Rainbow ring: many tiny arcs around the circle.
                    for (let deg = 0; deg < 360; deg += 4) {
                        const a0 = deg * Math.PI / 180
                        const a1 = (deg + 4) * Math.PI / 180
                        ctx.beginPath()
                        ctx.arc(cx, cy, (outerR + innerR) / 2, a0, a1)
                        ctx.strokeStyle = Qt.hsva(deg / 360, 1, 1, 1)
                        ctx.lineWidth = outerR - innerR
                        ctx.stroke()
                    }

                    // Dark centre so the "+" is readable.
                    ctx.beginPath()
                    ctx.arc(cx, cy, innerR - 1, 0, Math.PI * 2)
                    ctx.fillStyle = Theme.playerPanel
                    ctx.fill()

                    // Plus glyph.
                    ctx.strokeStyle = Theme.onArtwork
                    ctx.lineWidth = 1.5
                    ctx.lineCap = "round"
                    ctx.beginPath()
                    ctx.moveTo(cx - 3, cy)
                    ctx.lineTo(cx + 3, cy)
                    ctx.moveTo(cx, cy - 3)
                    ctx.lineTo(cx, cy + 3)
                    ctx.stroke()
                }
            }

            MouseArea {
                id: customMouse
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: {
                    colorPicker.value = swatches.value
                    colorPicker.open()
                }
            }
        }

        SubtitleColorWheelPicker {
            id: colorPicker
            presets: swatches.colors
            onAccepted: (color) => swatches.picked(color)
        }
    }

    component SubtitlePreview: Rectangle {
        id: preview
        property var style: SubtitleStyle.defaults

        Layout.fillWidth: true
        implicitHeight: 78
        radius: 10
        color: "#0b0e15"
        border.width: 1
        border.color: Theme.playerLine
        clip: true

        Rectangle {
            anchors.fill: parent
            radius: preview.radius
            gradient: Gradient {
                GradientStop { position: 0.0; color: "#20283a" }
                GradientStop { position: 1.0; color: "#07090d" }
            }
        }

        // Background box sits behind the text when enabled.
        Rectangle {
            visible: preview.style.boxEnabled
            anchors.centerIn: previewTextHost
            width: previewTextHost.width + 18
            height: previewTextHost.height + 8
            radius: 4
            color: SubtitleStyle.mpvColor(preview.style.shadowColor,
                                          preview.style.boxOpacity)
        }

        Item {
            id: previewTextHost
            anchors.horizontalCenter: parent.horizontalCenter
            anchors.bottom: parent.bottom
            anchors.bottomMargin: 14
            width: previewMain.implicitWidth
            height: previewMain.implicitHeight

            Text {
                id: previewMain
                z: 1
                text: "Sample subtitle text"
                color: preview.style.color
                opacity: preview.style.opacity
                font.family: preview.style.fontFamily
                font.pixelSize: Math.max(9, Math.round(15 * preview.style.scale))
                font.bold: preview.style.bold
                font.italic: preview.style.italic
                font.letterSpacing: preview.style.spacing
            }

            // Soft shadow behind the letters.
            Text {
                z: 0
                visible: !preview.style.boxEnabled && preview.style.shadowSize > 0
                x: Math.min(3, preview.style.shadowSize)
                y: Math.min(3, preview.style.shadowSize)
                text: previewMain.text
                color: preview.style.shadowColor
                font.family: previewMain.font.family
                font.pixelSize: previewMain.font.pixelSize
                font.bold: previewMain.font.bold
                font.italic: previewMain.font.italic
                font.letterSpacing: previewMain.font.letterSpacing
            }

            // Eight offset copies approximate the outline around the letters.
            Repeater {
                model: preview.style.outlineSize > 0
                    ? [[-1, 0], [1, 0], [0, -1], [0, 1],
                       [-0.7, -0.7], [0.7, -0.7], [-0.7, 0.7], [0.7, 0.7]]
                    : []
                delegate: Text {
                    required property var modelData
                    readonly property real d: Math.min(3, preview.style.outlineSize)
                    z: 0
                    x: modelData[0] * d
                    y: modelData[1] * d
                    text: previewMain.text
                    color: preview.style.outlineColor
                    font.family: previewMain.font.family
                    font.pixelSize: previewMain.font.pixelSize
                    font.bold: previewMain.font.bold
                    font.italic: previewMain.font.italic
                    font.letterSpacing: previewMain.font.letterSpacing
                }
            }
        }
    }

    component SettingLabel: Text {
        color: Theme.onArtwork
        font.pixelSize: 11
        font.bold: true
    }

    component GlassChip: Rectangle {
        property string text: ""
        property bool active: false
        signal clicked()

        radius: 12
        color: active ? Theme.accent : Theme.playerFill
        implicitWidth: chipLabel.implicitWidth + 20
        implicitHeight: 26

        Text {
            id: chipLabel
            anchors.centerIn: parent
            text: parent.text
            color: parent.active ? "white" : Theme.onArtworkMuted
            font.pixelSize: 11
        }
        MouseArea {
            anchors.fill: parent
            cursorShape: Qt.PointingHandCursor
            onClicked: parent.clicked()
        }
    }

    component GlassButton: Rectangle {
        property string label: ""
        signal clicked()

        width: btnLabel.implicitWidth + 22
        height: 30
        radius: 9
        color: btnMouse.containsMouse ? Theme.playerHover : Theme.playerFill

        Text {
            id: btnLabel
            anchors.centerIn: parent
            text: parent.label
            color: btnMouse.containsMouse ? Theme.accent : Theme.onArtwork
            font.pixelSize: 11
        }
        MouseArea {
            id: btnMouse
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: parent.clicked()
        }
    }

    component LabeledSlider: ColumnLayout {
        id: sliderRoot
        property string label: ""
        property real from: 0
        property real to: 1
        property real step: 0.1
        property real value: 0
        property string suffix: ""
        signal moved(real value)

        Layout.fillWidth: true
        spacing: 2

        RowLayout {
            Layout.fillWidth: true
            Text {
                Layout.fillWidth: true
                text: sliderRoot.label
                color: Theme.onArtworkMuted
                font.pixelSize: 11
            }
            Text {
                text: (Math.round(sliderRoot.value * 100) / 100) + sliderRoot.suffix
                color: Theme.accent
                font.pixelSize: 11
                font.bold: true
            }
        }
        ThemedSlider {
            id: slider
            Layout.fillWidth: true
            implicitHeight: 20
            from: sliderRoot.from
            to: sliderRoot.to
            stepSize: sliderRoot.step
            Component.onCompleted: value = sliderRoot.value
            onMoved: sliderRoot.moved(value)
            Connections {
                target: sliderRoot
                function onValueChanged() {
                    if (!slider.pressed) slider.value = sliderRoot.value
                }
            }
            Connections {
                target: card
                function onStyleRevisionChanged() {
                    slider.value = sliderRoot.value
                }
            }
        }
    }

    component TrackList: ColumnLayout {
        id: trackList
        property string kind: "audio"

        Layout.fillWidth: true
        spacing: 6

        Repeater {
            model: {
                const _ = card.trackTick
                const head = [{
                    "id": -1,
                    "lang": "",
                    "title": trackList.kind === "audio" ? "Auto (default)" : "Off / auto",
                    "selected": false
                }]
                return head.concat(card.tracks(trackList.kind))
            }
            delegate: Rectangle {
                required property var modelData
                readonly property int current: trackList.kind === "audio"
                    ? card.audioTrack : card.subTrack
                readonly property bool active: modelData.id === current
                Layout.fillWidth: true
                height: 30
                radius: 8
                color: active ? Theme.playerSelected : Theme.playerFill

                Text {
                    anchors.left: parent.left
                    anchors.leftMargin: 12
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.right: parent.right
                    anchors.rightMargin: 12
                    text: card.trackLabel(modelData)
                    color: active ? "white" : Theme.onArtworkMuted
                    font.pixelSize: 11
                    elide: Text.ElideRight
                }
                MouseArea {
                    anchors.fill: parent
                    cursorShape: Qt.PointingHandCursor
                    onClicked: {
                        if (trackList.kind === "audio") {
                            card.audioTrack = modelData.id
                            if (card.player) card.player.setProperty("aid", String(modelData.id))
                        } else {
                            card.subTrack = modelData.id
                            if (card.player) card.player.setProperty("sid", String(modelData.id))
                        }
                    }
                }
            }
        }
    }
}