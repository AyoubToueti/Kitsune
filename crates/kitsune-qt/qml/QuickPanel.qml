// The small panels that open above the control bar: track picker, playback
// speed, and the audio/subtitle delay steppers.
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

Item {
    id: panel

    property var player: null
    /// "" (closed), "tracks", "speed", "subDelay" or "audioDelay".
    property string kind: ""
    /// Space available above the control bar.
    property real maxHeight: 420

    // mpv properties read on demand have no change signal, so bindings that use
    // them also read this and are bumped by hand.
    property int tick: 0
    property real delay: 0
    property string audioId: ""
    property string subId: ""

    readonly property bool isDelay: kind === "subDelay" || kind === "audioDelay"
    readonly property string delayProperty: kind === "audioDelay" ? "audio-delay" : "sub-delay"

    // Fixed height of the scrollable track windows.
    readonly property real trackListHeight:
        Math.min(154, Math.max(80, panel.maxHeight - 160))

    // Current playback speed, clamped to the slider range.
    readonly property real currentSpeed: {
        if (panel.player === null) return 1
        const s = Number(panel.player.speed)
        if (!isFinite(s) || s <= 0) return 1
        return Math.max(0.25, Math.min(3, s))
    }

    visible: kind !== ""
    width: kind === "tracks" ? 460
        : (kind === "speed" ? 340 : 290)
    height: Math.min(maxHeight, body.implicitHeight + 28)

    onKindChanged: if (kind !== "") panel.refresh()

    function read(name) {
        if (panel.player === null) return ""
        const v = panel.player.getProperty(name)
        return (v === undefined || v === null) ? "" : String(v)
    }

    function refresh() {
        panel.audioId = panel.read("aid")
        panel.subId = panel.read("sub-visibility") === "no" ? "no" : panel.read("sid")
        // Read `kind` itself: `isDelay` and `delayProperty` may not have
        // caught up yet when this runs from onKindChanged.
        if (panel.kind === "subDelay" || panel.kind === "audioDelay") {
            const n = Number(panel.read(
                panel.kind === "audioDelay" ? "audio-delay" : "sub-delay"))
            panel.delay = isFinite(n) ? n : 0
        }
        panel.tick++
    }

    function tracks(type) {
        const _ = panel.tick
        const out = []
        const count = Number(panel.read("track-list/count")) || 0
        for (let i = 0; i < count; i++) {
            const base = "track-list/" + i + "/"
            if (panel.read(base + "type") !== type) continue
            const id = panel.read(base + "id")
            const parts = [panel.read(base + "lang"), panel.read(base + "title")]
                .filter(p => p.length > 0)
            out.push({ "id": id, "label": parts.join(" \u00b7 ") || "Track " + id })
        }
        // No "Off" entry anymore -- that is handled by the switch above.
        return out
    }

    function selectTrack(type, id) {
        if (panel.player === null) return
        if (type === "audio") {
            panel.player.setProperty("aid", id)
            panel.audioId = id
        } else {
            panel.player.setProperty("sid", id)
            panel.player.setProperty("sub-visibility", true)
            panel.subId = id
        }
    }

    /// Toggle subtitles completely off / on via the switch.
    function setSubtitleEnabled(on) {
        if (on) {
            if (panel.player !== null) panel.player.setProperty("sub-visibility", true)
            if (panel.subId === "no") {
                if (panel.player !== null) panel.player.setProperty("sid", "auto")
                panel.subId = "auto"
            }
        } else {
            if (panel.player !== null) {
                panel.player.setProperty("sid", "no")
                panel.player.setProperty("sub-visibility", false)
            }
            panel.subId = "no"
        }
    }

    function setSpeed(v) {
        const clamped = Math.max(0.25, Math.min(3, Math.round(v * 100) / 100))
        if (panel.player !== null) panel.player.setProperty("speed", String(clamped))
    }

    function setDelay(seconds) {
        const v = Math.round(Math.max(-600, Math.min(600, seconds)) * 100) / 100
        panel.delay = v
        if (panel.player !== null) panel.player.setProperty(panel.delayProperty, String(v))
    }

    function delayText(v) {
        return (v > 0 ? "+" : "") + v.toFixed(Math.abs(v * 10 - Math.round(v * 10)) > 0.001 ? 2 : 1)
    }

    Rectangle {
        anchors.fill: parent
        radius: 14
        color: Theme.playerPanel
    }

    // Keep clicks and the wheel away from the video underneath.
    MouseArea {
        anchors.fill: parent
        onWheel: function (wheel) { wheel.accepted = true }
    }

    Flickable {
        anchors.fill: parent
        anchors.margins: 14
        contentWidth: width
        contentHeight: body.implicitHeight
        boundsBehavior: Flickable.StopAtBounds
        clip: true

        ColumnLayout {
            id: body
            width: parent.width
            spacing: 10

            // ---- Subtitles and audio -------------------------------------
            RowLayout {
                visible: panel.kind === "tracks"
                Layout.fillWidth: true
                spacing: 14

                TrackColumn {
                    type: "sub"
                    title: "Subtitles"
                    delayKind: "subDelay"
                    showOffSwitch: true
                }

                // Centered 1px vertical divider.
                Rectangle {
                    Layout.preferredWidth: 1
                    Layout.fillHeight: true
                    color: Qt.rgba(1, 1, 1, 0.12)
                }

                TrackColumn {
                    type: "audio"
                    title: "Audio"
                    delayKind: "audioDelay"
                }
            }

            // ---- Speed ---------------------------------------------------
            Heading { visible: panel.kind === "speed"; text: "Playback speed" }

            RowLayout {
                visible: panel.kind === "speed"
                Layout.fillWidth: true
                spacing: 2

                Text {
                    Layout.alignment: Qt.AlignBaseline
                    text: panel.currentSpeed.toFixed(2)
                    color: Theme.onArtwork
                    font.pixelSize: 26
                    font.bold: true
                }
                Text {
                    Layout.alignment: Qt.AlignBaseline
                    text: "\u00d7"
                    color: Theme.onArtworkMuted
                    font.pixelSize: 14
                    font.bold: true
                }
                Item { Layout.fillWidth: true }
                RoundButton {
                    Layout.alignment: Qt.AlignVCenter
                    label: "\u2212"
                    onClicked: panel.setSpeed(panel.currentSpeed - 0.05)
                }
                RoundButton {
                    Layout.alignment: Qt.AlignVCenter
                    label: "+"
                    onClicked: panel.setSpeed(panel.currentSpeed + 0.05)
                }
            }

            Slider {
                id: speedSlider
                visible: panel.kind === "speed"
                Layout.fillWidth: true
                Layout.topMargin: 4
                from: 0.25
                to: 3
                stepSize: 0.05
                leftPadding: 8
                rightPadding: 8
                topPadding: 0
                bottomPadding: 0
                implicitHeight: 24

                Binding on value {
                    when: !speedSlider.pressed
                    value: panel.currentSpeed
                    restoreMode: Binding.RestoreNone
                }
                onMoved: panel.setSpeed(value)

                background: Item {
                    x: speedSlider.leftPadding
                    y: (speedSlider.height - height) / 2
                    width: speedSlider.availableWidth
                    height: 6

                    Rectangle {
                        anchors.fill: parent
                        radius: 3
                        color: Theme.playerFill
                    }
                    Rectangle {
                        width: Math.max(0, Math.min(1, speedSlider.visualPosition))
                            * parent.width
                        height: parent.height
                        radius: 3
                        color: Theme.accent
                    }
                }
                handle: Item {
                    x: speedSlider.leftPadding
                        + speedSlider.visualPosition
                            * (speedSlider.availableWidth - width)
                    y: (speedSlider.height - height) / 2
                    width: 16
                    height: 16

                    Rectangle {
                        anchors.centerIn: parent
                        width: 22
                        height: 22
                        radius: 11
                        color: Theme.accent
                        opacity: 0.35
                    }
                    Rectangle {
                        anchors.fill: parent
                        radius: 8
                        color: "white"
                    }
                }
            }

            RowLayout {
                visible: panel.kind === "speed"
                Layout.fillWidth: true
                Layout.topMargin: -4
                spacing: 0

                Text { text: "0.25\u00d7"; color: Theme.onArtworkFaint; font.pixelSize: 10 }
                Item { Layout.fillWidth: true }
                Text { text: "1\u00d7"; color: Theme.onArtworkFaint; font.pixelSize: 10 }
                Item { Layout.fillWidth: true }
                Text { text: "2\u00d7"; color: Theme.onArtworkFaint; font.pixelSize: 10 }
                Item { Layout.fillWidth: true }
                Text { text: "3\u00d7"; color: Theme.onArtworkFaint; font.pixelSize: 10 }
            }

            RowLayout {
                visible: panel.kind === "speed"
                Layout.fillWidth: true
                spacing: 6

                Repeater {
                    model: [0.75, 1, 1.25, 1.5, 2]
                    delegate: Chip {
                        required property real modelData
                        label: modelData + "\u00d7"
                        active: Math.abs(panel.currentSpeed - modelData) < 0.001
                        onClicked: panel.setSpeed(modelData)
                    }
                }
                Item { Layout.fillWidth: true }
                Chip {
                    label: "Reset"
                    ghost: true
                    onClicked: panel.setSpeed(1)
                }
            }

            // ---- Delay ---------------------------------------------------
            RowLayout {
                visible: panel.isDelay
                Layout.fillWidth: true
                Pill {
                    label: "\u2039"
                    onClicked: panel.kind = "tracks"
                }
                Heading {
                    Layout.fillWidth: true
                    text: panel.kind === "audioDelay" ? "Audio delay" : "Subtitle delay"
                }
            }
            RowLayout {
                visible: panel.isDelay
                Layout.fillWidth: true
                spacing: 8

                StepButton { label: "\u2212"; step: -0.1 }
                TextField {
                    id: delayField
                    Layout.fillWidth: true
                    Layout.preferredHeight: 40
                    horizontalAlignment: TextInput.AlignHCenter
                    color: Theme.onArtwork
                    font.pixelSize: 18
                    font.bold: true
                    selectByMouse: true
                    inputMethodHints: Qt.ImhFormattedNumbersOnly
                    background: Rectangle {
                        radius: 10
                        color: Theme.playerFill
                        border.width: delayField.activeFocus ? 1 : 0
                        border.color: Theme.accent
                    }
                    // Show the live value except while the reader is typing.
                    Binding on text {
                        when: !delayField.activeFocus
                        value: panel.delayText(panel.delay) + " s"
                        restoreMode: Binding.RestoreNone
                    }
                    onActiveFocusChanged: if (activeFocus) {
                        text = panel.delayText(panel.delay)
                        selectAll()
                    }
                    onTextEdited: {
                        // Apply as it is typed, once it reads as a number.
                        const t = text.trim().replace(",", ".")
                        if (/^[+-]?(\d+(\.\d+)?|\.\d+)$/.test(t)) panel.setDelay(Number(t))
                    }
                    Keys.onReturnPressed: panel.releaseKeyboard()
                    Keys.onEnterPressed: panel.releaseKeyboard()
                }
                StepButton { label: "+"; step: 0.1 }
            }
            Text {
                visible: panel.isDelay
                Layout.fillWidth: true
                horizontalAlignment: Text.AlignHCenter
                wrapMode: Text.WordWrap
                color: Theme.onArtworkFaint
                font.pixelSize: 10
                text: panel.kind === "audioDelay"
                    ? "+ plays the sound later, \u2212 plays it sooner"
                    : "+ shows subtitles later, \u2212 shows them sooner"
            }
            RowLayout {
                visible: panel.isDelay
                Layout.fillWidth: true
                spacing: 8
                Pill {
                    Layout.fillWidth: true
                    active: true
                    label: panel.player !== null && panel.player.paused ? "Play" : "Pause"
                    onClicked: if (panel.player) panel.player.command(["cycle", "pause"])
                }
                Pill {
                    label: "Reset"
                    onClicked: {
                        panel.releaseKeyboard()
                        panel.setDelay(0)
                    }
                }
            }

        }
    }

    /// Hand the keyboard back to the player's shortcuts.
    signal releaseKeyboardRequested()
    function releaseKeyboard() {
        delayField.focus = false
        panel.releaseKeyboardRequested()
    }

    component Heading: Text {
        color: Theme.onArtwork
        font.pixelSize: 13
        font.bold: true
    }

    component Pill: Rectangle {
        id: pill
        property string label: ""
        property bool active: false
        signal clicked()

        implicitWidth: Math.max(30, pillText.implicitWidth + 24)
        implicitHeight: 30
        radius: height / 2
        color: active ? Theme.accent
            : (pillMouse.containsMouse ? Theme.playerHover : Theme.playerFill)

        Text {
            id: pillText
            anchors.centerIn: parent
            text: pill.label
            color: Theme.onArtwork
            font.pixelSize: 11
            font.bold: pill.active
        }
        MouseArea {
            id: pillMouse
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: pill.clicked()
        }
    }

    // Holding the button keeps stepping.
    component StepButton: AbstractButton {
        id: stepper
        property string label: ""
        property real step: 0.1

        implicitWidth: 40
        implicitHeight: 40
        focusPolicy: Qt.NoFocus
        autoRepeat: true
        autoRepeatDelay: 400
        autoRepeatInterval: 80
        hoverEnabled: true
        onClicked: {
            panel.releaseKeyboard()
            panel.setDelay(panel.delay + stepper.step)
        }
        background: Rectangle {
            radius: 20
            color: stepper.down ? Theme.accent
                : (stepper.hovered ? Theme.playerHover : Theme.playerFill)
        }
        contentItem: Text {
            text: stepper.label
            color: Theme.onArtwork
            font.pixelSize: 20
            horizontalAlignment: Text.AlignHCenter
            verticalAlignment: Text.AlignVCenter
        }
    }

    // On/off switch used for the "Subtitles" toggle.
    component ToggleSwitch: Item {
        id: sw
        property bool checked: false
        signal toggled(bool checked)

        implicitWidth: 40
        implicitHeight: 22

        Rectangle {
            anchors.fill: parent
            radius: height / 2
            color: sw.checked ? Theme.accent : Theme.playerFill
        }
        Rectangle {
            width: parent.height - 6
            height: width
            radius: width / 2
            y: 3
            x: sw.checked ? parent.width - width - 3 : 3
            color: "white"
            Behavior on x { NumberAnimation { duration: 120; easing.type: Easing.OutCubic } }
        }
        MouseArea {
            anchors.fill: parent
            cursorShape: Qt.PointingHandCursor
            onClicked: sw.toggled(!sw.checked)
        }
    }

    // Speed stepper button (round, 32x32).
    component RoundButton: Rectangle {
        id: rbtn
        property string label: ""
        signal clicked()

        implicitWidth: 32
        implicitHeight: 32
        radius: 16
        color: rbtnMouse.containsMouse ? Theme.playerHover : Theme.playerFill

        Text {
            anchors.centerIn: parent
            text: rbtn.label
            color: Theme.onArtwork
            font.pixelSize: 18
            font.bold: true
        }
        MouseArea {
            id: rbtnMouse
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: rbtn.clicked()
        }
    }

    // Speed preset chip / Reset chip.
    component Chip: Rectangle {
        id: chip
        property string label: ""
        property bool active: false
        property bool ghost: false
        signal clicked()

        implicitWidth: chipText.implicitWidth + 22
        implicitHeight: 28
        radius: 8
        color: active ? Theme.accent
            : (chipMouse.containsMouse ? Theme.playerHover
                : (ghost ? "transparent" : Theme.playerFill))
        border.width: ghost && !chipMouse.containsMouse ? 1 : 0
        border.color: Qt.rgba(1, 1, 1, 0.10)

        Text {
            id: chipText
            anchors.centerIn: parent
            text: chip.label
            color: chip.active ? "#190a0e"
                : (chipMouse.containsMouse && chip.ghost
                    ? Theme.onArtwork : Theme.onArtworkMuted)
            font.pixelSize: 11
            font.bold: true
        }
        MouseArea {
            id: chipMouse
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: chip.clicked()
        }
    }

    component TrackColumn: ColumnLayout {
        id: column
        property string type: "sub"
        property string title: ""
        property string delayKind: ""
        property bool showOffSwitch: false

        Layout.fillWidth: true
        Layout.preferredWidth: 1
        Layout.alignment: Qt.AlignTop
        spacing: 6

        // Symmetric header: fixed 30px height on both columns.
        RowLayout {
            Layout.fillWidth: true
            Layout.preferredHeight: 30
            spacing: 8

            Heading {
                Layout.fillWidth: true
                Layout.alignment: Qt.AlignVCenter
                text: column.title
            }
            ToggleSwitch {
                visible: column.showOffSwitch
                Layout.alignment: Qt.AlignVCenter
                checked: panel.subId !== "no"
                onToggled: function (on) { panel.setSubtitleEnabled(on) }
            }
            // Matching spacer keeps the Audio header the same height as Subtitles.
            Item {
                visible: !column.showOffSwitch
                Layout.preferredWidth: 40
                Layout.preferredHeight: 22
                Layout.alignment: Qt.AlignVCenter
            }
        }

        // Fixed-height window; scrolls with wheel/touch, no visible scrollbar.
        ListView {
            Layout.fillWidth: true
            Layout.preferredHeight: panel.trackListHeight
            clip: true
            spacing: 2
            boundsBehavior: Flickable.StopAtBounds
            model: panel.kind === "tracks" ? panel.tracks(column.type) : []

            delegate: Rectangle {
                id: trackRow
                required property var modelData
                readonly property bool active: modelData.id
                    === (column.type === "audio" ? panel.audioId : panel.subId)
                width: ListView.view.width
                height: 30
                radius: 8
                color: active ? Theme.playerSelected
                    : (trackMouse.containsMouse ? Theme.playerHover : "transparent")

                Text {
                    anchors.fill: parent
                    anchors.leftMargin: 10
                    anchors.rightMargin: 10
                    verticalAlignment: Text.AlignVCenter
                    text: trackRow.modelData.label
                    color: trackRow.active ? Theme.onArtwork : Theme.onArtworkMuted
                    font.pixelSize: 11
                    elide: Text.ElideRight
                }
                MouseArea {
                    id: trackMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: panel.selectTrack(column.type, trackRow.modelData.id)
                }
            }
        }

        RowLayout {
            Layout.fillWidth: true
            spacing: 6
            Pill {
                Layout.fillWidth: true
                label: "Delay"
                onClicked: panel.kind = column.delayKind
            }
        }
    }
}