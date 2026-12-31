import QtQuick
import QtQuick.Controls
import QtQuick.Effects
import QtQuick.Layouts
import com.kitsune.app

Item {
    id: root

    property string banner: ""
    property string cover: ""
    property string animeTitle: ""
    property string episodeTitle: ""
    property string deviceName: ""
    property bool connecting: false
    property bool busy: false
    property bool paused: false
    property bool controllable: true
    property string error: ""
    property real position: 0
    property real duration: 0

    signal togglePlayback()
    signal seekTo(real seconds)
    signal seekBy(real seconds)
    signal stopCast()
    signal cancelCast()

    property bool scrubbing: false
    property real scrubFraction: 0
    property bool barHovered: false

    readonly property string artUrl: banner.length > 0 ? banner : cover
    readonly property string tvName: deviceName.length > 0 ? deviceName : "TV"

    // The backend may hand us "Chromecast at 192.168.1.21:8009" when the
    // friendly name is unknown. Split that so the name can be the headline
    // and the address can sit in the quiet status row. Plain names pass
    // through untouched.
    readonly property string deviceHeadline: {
        const raw = tvName
        const at = raw.indexOf(" at ")
        return at > 0 ? raw.slice(0, at) : raw
    }
    readonly property string deviceAddress: {
        const raw = tvName
        const at = raw.indexOf(" at ")
        return at > 0 ? raw.slice(at + 4) : ""
    }

    readonly property string statusText: connecting
        ? "Connecting\u2026"
        : (paused ? "Paused" : "Casting")

    readonly property real safeDuration: duration > 0 ? duration : 0
    readonly property real currentSeconds: {
        if (scrubbing && safeDuration > 0) return scrubFraction * safeDuration
        if (safeDuration > 0) return Math.max(0, Math.min(position, safeDuration))
        return Math.max(0, position)
    }
    readonly property real progressFraction: safeDuration > 0
        ? Math.max(0, Math.min(currentSeconds / safeDuration, 1)) : 0

    readonly property real iconSize: Math.min(84, Math.max(56, height * 0.12))
    // Rings pulse while the cast is live (and while connecting).
    readonly property bool pulseActive: root.visible && !root.paused

    function fmt(seconds) {
        if (!isFinite(seconds) || seconds <= 0) return "00:00"
        const total = Math.floor(seconds)
        const s = total % 60
        const m = Math.floor(total / 60) % 60
        const h = Math.floor(total / 3600)
        const ss = s < 10 ? "0" + s : "" + s
        const mm = m < 10 ? "0" + m : "" + m
        return h > 0 ? h + ":" + mm + ":" + ss : mm + ":" + ss
    }

    visible: false

    Rectangle {
        anchors.fill: parent
        color: "#07070a"
    }

    Image {
        id: artSource
        anchors.fill: parent
        source: root.artUrl
        fillMode: Image.PreserveAspectCrop
        asynchronous: true
        mipmap: false
        smooth: false
        visible: false
    }

    MultiEffect {
        anchors.fill: parent
        source: artSource
        visible: root.artUrl.length > 0
        blurEnabled: true
        blur: 1.0
        blurMax: 64
        saturation: -0.35
        opacity: 0.9
    }

    Rectangle {
        anchors.fill: parent
        gradient: Gradient {
            GradientStop { position: 0.0;  color: Qt.rgba(0.02, 0.02, 0.04, 0.62) }
            GradientStop { position: 0.55; color: Qt.rgba(0.02, 0.02, 0.04, 0.72) }
            GradientStop { position: 1.0;  color: Qt.rgba(0.01, 0.01, 0.03, 0.9) }
        }
    }

    // Ambient accent wash from the top -- the design's radial glow at
    // 50% 14%, approximated with a vertical gradient (Rectangle's Gradient
    // has no radial mode without pulling in QtQuick.Shapes).
    Rectangle {
        anchors.top: parent.top
        anchors.left: parent.left
        anchors.right: parent.right
        height: parent.height * 0.55
        gradient: Gradient {
            GradientStop {
                position: 0.0
                color: Qt.rgba(Theme.accent.r, Theme.accent.g, Theme.accent.b, 0.16)
            }
            GradientStop { position: 1.0; color: "transparent" }
        }
    }

    MouseArea {
        anchors.fill: parent
        acceptedButtons: Qt.AllButtons
        onWheel: function (wheel) { wheel.accepted = true }
    }

    // When paused (or hidden) the rings must not sit frozen at some
    // mid-animation opacity. Ring A's animation is bound to pulseActive so
    // its onRunningChanged resets it; Ring B is started/stopped by hand, so
    // stop it here and let its onRunningChanged reset it.
    onPulseActiveChanged: {
        if (!root.pulseActive) ringBAnim.stop()
    }

    Column {
        anchors.centerIn: parent
        width: Math.min(parent.width - 80, 440)
        spacing: 8

        // ---- Orb: pulsing rings + accent circle + cast glyph ------------
        Item {
            anchors.horizontalCenter: parent.horizontalCenter
            width: root.iconSize
            height: root.iconSize

            Rectangle {
                id: ringA
                anchors.centerIn: parent
                width: root.iconSize
                height: width
                radius: width / 2
                color: "transparent"
                border.width: 1
                border.color: Theme.accent
                opacity: 0
                scale: 0.8

                SequentialAnimation {
                    id: ringAAnim
                    loops: Animation.Infinite
                    running: root.pulseActive
                    onRunningChanged: {
                        if (!running) {
                            ringA.opacity = 0
                            ringA.scale = 0.8
                        }
                    }

                    ParallelAnimation {
                        NumberAnimation {
                            target: ringA
                            property: "scale"
                            from: 0.8; to: 1.75
                            duration: 2800
                            easing.type: Easing.OutCubic
                        }
                        NumberAnimation {
                            target: ringA
                            property: "opacity"
                            from: 0.7; to: 0
                            duration: 2800
                            easing.type: Easing.OutCubic
                        }
                    }
                }
            }

            Rectangle {
                id: ringB
                anchors.centerIn: parent
                width: root.iconSize
                height: width
                radius: width / 2
                color: "transparent"
                border.width: 1
                border.color: Theme.accent
                opacity: 0
                scale: 0.8

                SequentialAnimation {
                    id: ringBAnim
                    loops: Animation.Infinite
                    onRunningChanged: {
                        if (!running) {
                            ringB.opacity = 0
                            ringB.scale = 0.8
                        }
                    }

                    ParallelAnimation {
                        NumberAnimation {
                            target: ringB
                            property: "scale"
                            from: 0.8; to: 1.75
                            duration: 2800
                            easing.type: Easing.OutCubic
                        }
                        NumberAnimation {
                            target: ringB
                            property: "opacity"
                            from: 0.7; to: 0
                            duration: 2800
                            easing.type: Easing.OutCubic
                        }
                    }
                }
            }

            // One-shot delay so the second ring runs half a cycle behind the
            // first, then both loop at 2.8s. A leading PauseAnimation inside
            // the loop would stretch ring B's period to 4.2s instead.
            Timer {
                id: ringBDelay
                interval: 1400
                repeat: false
                running: root.pulseActive
                onTriggered: ringBAnim.start()
            }

            Rectangle {
                anchors.centerIn: parent
                width: root.iconSize
                height: root.iconSize
                radius: width / 2
                color: Qt.rgba(Theme.accent.r, Theme.accent.g, Theme.accent.b, 0.14)
                border.width: 1
                border.color: Qt.rgba(Theme.accent.r, Theme.accent.g, Theme.accent.b, 0.42)

                PlayerIcon {
                    anchors.centerIn: parent
                    width: parent.width * 0.36
                    height: width
                    kind: "cast"
                    color: Theme.accent
                }
            }
        }

        // ---- Device name is the headline -------------------------------
        Text {
            anchors.horizontalCenter: parent.horizontalCenter
            width: parent.width
            text: root.deviceHeadline
            color: Theme.onArtwork
            font.pixelSize: Math.min(24, Math.max(17, root.height * 0.034))
            font.bold: true
            horizontalAlignment: Text.AlignHCenter
            elide: Text.ElideRight
            maximumLineCount: 2
            wrapMode: Text.WordWrap
        }

        // ---- Status row: dot + state + address --------------------------
        Row {
            anchors.horizontalCenter: parent.horizontalCenter
            spacing: 6

            Rectangle {
                anchors.verticalCenter: parent.verticalCenter
                width: 6
                height: 6
                radius: 3
                color: root.connecting ? Theme.healthYellow : Theme.healthGreen
            }

            Text {
                anchors.verticalCenter: parent.verticalCenter
                text: root.statusText
                color: Theme.onArtworkMuted
                font.pixelSize: 10
                font.weight: Font.DemiBold
            }

            Text {
                anchors.verticalCenter: parent.verticalCenter
                visible: root.deviceAddress.length > 0
                text: "\u00b7 " + root.deviceAddress
                color: Theme.onArtworkFaint
                font.pixelSize: 9
                font.family: "monospace"
            }
        }

        // ---- What's playing ---------------------------------------------
        Text {
            anchors.horizontalCenter: parent.horizontalCenter
            width: parent.width
            text: root.animeTitle.length > 0 ? root.animeTitle : "Remote playback"
            color: Theme.onArtwork
            font.pixelSize: Math.min(26, Math.max(18, root.height * 0.04))
            font.bold: true
            horizontalAlignment: Text.AlignHCenter
            elide: Text.ElideRight
            maximumLineCount: 2
            wrapMode: Text.WordWrap
        }

        Text {
            anchors.horizontalCenter: parent.horizontalCenter
            width: parent.width
            visible: root.episodeTitle.length > 0
            text: root.episodeTitle
            color: Theme.onArtworkMuted
            font.pixelSize: 12
            horizontalAlignment: Text.AlignHCenter
            elide: Text.ElideRight
            maximumLineCount: 2
            wrapMode: Text.WordWrap
        }

        // ---- Seek bar + compact time line --------------------------------
        Column {
            anchors.horizontalCenter: parent.horizontalCenter
            width: Math.min(parent.width, 300)
            spacing: 6
            visible: !root.connecting
            opacity: root.controllable ? 1 : 0.45

            Item {
                id: castSeek
                width: parent.width
                height: 18

                function fractionAt(x) {
                    return Math.max(0, Math.min(1, x / width))
                }

                Rectangle {
                    anchors.verticalCenter: parent.verticalCenter
                    width: parent.width
                    height: root.barHovered || root.scrubbing ? 6 : 4
                    radius: height / 2
                    color: Theme.playerHover
                    Behavior on height { NumberAnimation { duration: 120 } }
                }

                Rectangle {
                    anchors.verticalCenter: parent.verticalCenter
                    width: parent.width * root.progressFraction
                    height: root.barHovered || root.scrubbing ? 6 : 4
                    radius: height / 2
                    gradient: Gradient {
                        orientation: Gradient.Horizontal
                        GradientStop { position: 0.0; color: Theme.accent }
                        GradientStop { position: 1.0; color: Theme.accentHover }
                    }
                    Behavior on height { NumberAnimation { duration: 120 } }
                }

                Rectangle {
                    visible: root.safeDuration > 0
                    x: Math.min(parent.width - width,
                                Math.max(0, parent.width * root.progressFraction - width / 2))
                    anchors.verticalCenter: parent.verticalCenter
                    width: 12
                    height: 12
                    radius: 6
                    color: Theme.accent
                    border.width: 2
                    border.color: Theme.playerPanel
                }

                MouseArea {
                    anchors.fill: parent
                    enabled: root.controllable && root.safeDuration > 0
                    hoverEnabled: true
                    cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor

                    onEntered: root.barHovered = true
                    onExited: root.barHovered = false

                    onPressed: function (mouse) {
                        root.scrubFraction = castSeek.fractionAt(mouse.x)
                        root.scrubbing = true
                    }
                    onPositionChanged: function (mouse) {
                        if (root.scrubbing)
                            root.scrubFraction = castSeek.fractionAt(mouse.x)
                    }
                    onReleased: {
                        if (!root.scrubbing) return
                        root.scrubbing = false
                        root.seekTo(root.scrubFraction * root.safeDuration)
                    }
                    onCanceled: root.scrubbing = false
                }
            }

            Row {
                anchors.horizontalCenter: parent.horizontalCenter
                spacing: 5

                Text {
                    text: root.fmt(root.currentSeconds)
                    color: Theme.accent
                    font.pixelSize: 10
                    font.family: "monospace"
                    font.bold: true
                }
                Text {
                    text: "/"
                    color: Theme.onArtworkFaint
                    font.pixelSize: 10
                }
                Text {
                    text: root.fmt(root.safeDuration)
                    color: Theme.onArtworkMuted
                    font.pixelSize: 10
                    font.family: "monospace"
                    font.bold: true
                }
            }
        }

        // ---- Transport ---------------------------------------------------
        RowLayout {
            anchors.horizontalCenter: parent.horizontalCenter
            visible: !root.connecting
            enabled: root.controllable
            opacity: enabled ? 1 : 0.45
            spacing: 14

            CastRoundButton {
                icon: "rewind"
                tip: "Back 10 seconds"
                onClicked: root.seekBy(-10)
            }

            CastRoundButton {
                icon: root.paused ? "play" : "pause"
                tip: root.paused ? "Resume on TV" : "Pause on TV"
                primary: true
                onClicked: root.togglePlayback()
            }

            CastRoundButton {
                icon: "forward"
                tip: "Forward 10 seconds"
                onClicked: root.seekBy(10)
            }
        }

        // ---- Quiet stop / cancel ----------------------------------------
        Rectangle {
            anchors.horizontalCenter: parent.horizontalCenter
            height: 30
            radius: 8
            color: stopMouse.containsMouse
                   ? Qt.rgba(Theme.danger.r, Theme.danger.g, Theme.danger.b, 0.10)
                   : "transparent"
            implicitWidth: stopLabel.implicitWidth + 24

            Text {
                id: stopLabel
                anchors.centerIn: parent
                text: root.connecting
                      ? "CANCEL CASTING"
                      : (root.busy ? "STOPPING…" : "STOP CASTING")
                color: stopMouse.containsMouse ? Theme.danger : Theme.onArtworkMuted
                font.pixelSize: 10
                font.bold: true
                font.letterSpacing: 1.2
            }

            MouseArea {
                id: stopMouse
                anchors.fill: parent
                hoverEnabled: true
                enabled: root.connecting || !root.busy
                cursorShape: Qt.PointingHandCursor
                onClicked: {
                    if (root.connecting) root.cancelCast()
                    else root.stopCast()
                }
            }
        }

        Text {
            anchors.horizontalCenter: parent.horizontalCenter
            width: parent.width
            visible: root.error.length > 0
            text: root.error
            color: Theme.danger
            font.pixelSize: 11
            horizontalAlignment: Text.AlignHCenter
            wrapMode: Text.WordWrap
            maximumLineCount: 3
            elide: Text.ElideRight
        }
    }

    component CastRoundButton: Rectangle {
        id: control

        property string icon: ""
        property string tip: ""
        property bool primary: false

        signal clicked()

        width: primary ? 48 : 38
        height: width
        radius: width / 2
        color: primary
            ? (mouse.containsMouse ? Theme.accentHover : Theme.accent)
            : (mouse.containsMouse ? Theme.playerHover : Theme.playerFill)
        border.width: primary ? 0 : 1
        border.color: Theme.glassBorder

        PlayerIcon {
            anchors.centerIn: parent
            width: parent.width * (control.primary ? 0.36 : 0.4)
            height: width
            kind: control.icon
            color: control.primary ? "white" : Theme.onArtwork
        }

        ToolTip.visible: mouse.containsMouse && control.tip.length > 0
        ToolTip.text: control.tip
        ToolTip.delay: 400

        MouseArea {
            id: mouse
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: control.clicked()
        }
    }
}