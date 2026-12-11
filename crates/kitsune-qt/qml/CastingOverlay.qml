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

    readonly property string artUrl: banner.length > 0 ? banner : cover
    readonly property string tvName: deviceName.length > 0 ? deviceName : "TV"
    readonly property string statusText: connecting
        ? "Connecting to " + tvName + "\u2026"
        : (paused ? "Paused on " + tvName : "Playing on " + tvName)
    readonly property real iconSize: Math.min(104, Math.max(72, height * 0.14))
    readonly property real safeDuration: duration > 0 ? duration : 0
    readonly property real currentSeconds: {
        if (scrubbing && safeDuration > 0) return scrubFraction * safeDuration
        if (safeDuration > 0) return Math.max(0, Math.min(position, safeDuration))
        return Math.max(0, position)
    }
    readonly property real progressFraction: safeDuration > 0
        ? Math.max(0, Math.min(currentSeconds / safeDuration, 1)) : 0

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
        color: Theme.surface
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
            GradientStop {
                position: 0.0
                color: Qt.rgba(0.02, 0.02, 0.04, 0.62)
            }
            GradientStop {
                position: 0.55
                color: Qt.rgba(0.02, 0.02, 0.04, 0.72)
            }
            GradientStop {
                position: 1.0
                color: Qt.rgba(0.01, 0.01, 0.03, 0.9)
            }
        }
    }

    Rectangle {
        anchors.fill: parent
        gradient: Gradient {
            orientation: Gradient.Vertical
            GradientStop {
                position: 0.0
                color: Qt.rgba(0.85, 0.12, 0.2, 0.10)
            }
            GradientStop {
                position: 0.5
                color: "transparent"
            }
            GradientStop {
                position: 1.0
                color: Qt.rgba(0.0, 0.0, 0.0, 0.34)
            }
        }
    }

    MouseArea {
        anchors.fill: parent
        acceptedButtons: Qt.AllButtons
        onWheel: function (wheel) { wheel.accepted = true }
    }

    Column {
        anchors.centerIn: parent
        width: Math.min(parent.width - 80, 680)
        spacing: 12

        Item {
            anchors.horizontalCenter: parent.horizontalCenter
            width: root.iconSize
            height: root.iconSize

            Rectangle {
                id: pulseRing
                anchors.centerIn: parent
                width: root.iconSize * 0.82
                height: width
                radius: width / 2
                color: "transparent"
                border.width: 1
                border.color: Theme.accent
                opacity: 0.6

                SequentialAnimation on scale {
                    loops: Animation.Infinite
                    running: root.visible && !root.paused
                    NumberAnimation {
                        from: 0.9
                        to: 1.35
                        duration: 1500
                        easing.type: Easing.OutCubic
                    }
                    NumberAnimation {
                        from: 1.35
                        to: 0.9
                        duration: 0
                    }
                }

                SequentialAnimation on opacity {
                    loops: Animation.Infinite
                    running: root.visible && !root.paused
                    NumberAnimation {
                        from: 0.55
                        to: 0.0
                        duration: 1500
                        easing.type: Easing.OutCubic
                    }
                    NumberAnimation {
                        from: 0.0
                        to: 0.55
                        duration: 0
                    }
                }
            }

            Rectangle {
                anchors.centerIn: parent
                width: root.iconSize * 0.64
                height: width
                radius: width / 2
                color: Qt.rgba(0.05, 0.05, 0.08, 0.9)
                border.width: 1
                border.color: Theme.glassBorderHover

                PlayerIcon {
                    anchors.centerIn: parent
                    width: parent.width * 0.38
                    height: width
                    kind: "cast"
                    color: Theme.accent
                }
            }
        }

        Text {
            anchors.horizontalCenter: parent.horizontalCenter
            text: root.statusText
            color: Theme.accent
            font.pixelSize: 12
            font.bold: true
            font.letterSpacing: 1.2
        }

        Text {
            anchors.horizontalCenter: parent.horizontalCenter
            width: parent.width
            text: root.animeTitle.length > 0 ? root.animeTitle : "Remote playback"
            color: Theme.ink
            font.pixelSize: Math.min(28, Math.max(20, root.height * 0.04))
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
            color: Theme.inkMuted
            font.pixelSize: 14
            horizontalAlignment: Text.AlignHCenter
            elide: Text.ElideRight
            maximumLineCount: 2
            wrapMode: Text.WordWrap
        }

        Rectangle {
            anchors.horizontalCenter: parent.horizontalCenter
            height: 24
            radius: 12
            implicitWidth: remoteLabel.implicitWidth + 20
            color: Theme.glassFillSubtle
            border.width: 1
            border.color: Theme.glassBorder

            Text {
                id: remoteLabel
                anchors.centerIn: parent
                text: "REMOTE PLAYBACK"
                color: Theme.inkFaint
                font.pixelSize: 9
                font.bold: true
                font.letterSpacing: 1.3
            }
        }

        RowLayout {
            anchors.horizontalCenter: parent.horizontalCenter
            visible: !root.connecting
            spacing: 18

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

        Column {
            width: parent.width
            visible: !root.connecting
            spacing: 6

            RowLayout {
                width: parent.width
                spacing: 10

                Text {
                    text: root.fmt(root.currentSeconds)
                    color: Theme.accent
                    font.pixelSize: 11
                    font.family: "monospace"
                    font.bold: true
                }

                Item {
                    id: castSeek
                    Layout.fillWidth: true
                    height: 22

                    function fractionAt(x) {
                        return Math.max(0, Math.min(1, x / width))
                    }

                    Rectangle {
                        anchors.verticalCenter: parent.verticalCenter
                        width: parent.width
                        height: 6
                        radius: 3
                        color: Theme.glassFillHover
                    }

                    Rectangle {
                        anchors.verticalCenter: parent.verticalCenter
                        width: parent.width * root.progressFraction
                        height: 6
                        radius: 3
                        gradient: Gradient {
                            orientation: Gradient.Horizontal
                            GradientStop {
                                position: 0.0
                                color: Theme.accent
                            }
                            GradientStop {
                                position: 1.0
                                color: Theme.accentHover
                            }
                        }
                    }

                    Rectangle {
                        visible: root.safeDuration > 0
                        x: Math.min(parent.width - width,
                                    Math.max(0, parent.width * root.progressFraction - width / 2))
                        anchors.verticalCenter: parent.verticalCenter
                        width: 14
                        height: 14
                        radius: 7
                        color: Theme.accent
                        border.width: 2
                        border.color: Theme.surfaceRaised
                    }

                    MouseArea {
                        anchors.fill: parent
                        enabled: root.controllable && root.safeDuration > 0
                        cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor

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

                Text {
                    text: root.fmt(root.safeDuration)
                    color: Theme.inkMuted
                    font.pixelSize: 11
                    font.family: "monospace"
                    font.bold: true
                }
            }
        }

        Rectangle {
            anchors.horizontalCenter: parent.horizontalCenter
            height: 34
            radius: 17
            color: stopMouse.containsMouse
                   ? Qt.rgba(0.78, 0.24, 0.30, 0.22)
                   : Theme.glassFillSubtle
            border.width: 1
            border.color: stopMouse.containsMouse ? Theme.danger : Theme.glassBorder
            implicitWidth: stopLabel.implicitWidth + 28

            Text {
                id: stopLabel
                anchors.centerIn: parent
                text: root.connecting ? "Cancel casting" : "Stop Casting"
                color: stopMouse.containsMouse ? Theme.danger : Theme.inkMuted
                font.pixelSize: 11
                font.bold: true
            }

            MouseArea {
                id: stopMouse
                anchors.fill: parent
                hoverEnabled: true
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

        width: primary ? 64 : 48
        height: width
        radius: width / 2
        color: primary
            ? (mouse.containsMouse ? Theme.accentHover : Theme.accent)
            : (mouse.containsMouse ? Theme.glassFillHover : Theme.glassFillSubtle)
        border.width: primary ? 0 : 1
        border.color: Theme.glassBorder

        PlayerIcon {
            anchors.centerIn: parent
            width: parent.width * (control.primary ? 0.34 : 0.38)
            height: width
            kind: control.icon
            color: control.primary ? "white" : Theme.ink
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
