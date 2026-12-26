// End-of-episode prompt shown in the bottom-right of the player.
//
// Everything here is sized as a fraction of the player viewport (and of the
// card itself), never as fixed pixels, so the card stays proportional in both
// windowed and fullscreen playback. The background is the next episode's
// thumbnail from the anime page, with a dark scrim so the title and controls
// remain readable over any artwork.
import QtQuick
import QtQuick.Layouts
import QtQuick.Effects

Item {
    id: root

    property int episodeNumber: 0
    property string episodeTitle: ""
    property string thumbnail: ""
    // 1 at the start of the countdown window, 0 when the file ends.
    property real progress: 1.0
    property real remainingSeconds: 0
    property bool autoNext: true
    // Fullscreen uses a smaller card so the controls and artwork keep the
    // focus on a large display.
    property bool fullscreen: false
    // The player control banner lifts the card instead of covering it.
    property bool controlsVisible: false
    property real controlsHeight: 0
    // Gentle pulse on the manual-only button so it reads as the next action.
    property real attention: 0

    signal continueRequested()
    signal cancelRequested()

    function fmt(seconds) {
        if (!isFinite(seconds) || seconds <= 0) return "00:00"
        const total = Math.ceil(seconds)
        const s = total % 60
        const m = Math.floor(total / 60) % 60
        const h = Math.floor(total / 3600)
        const ss = s < 10 ? "0" + s : "" + s
        const mm = m < 10 ? "0" + m : "" + m
        return h > 0 ? h + ":" + mm + ":" + ss : mm + ":" + ss
    }

    readonly property real viewportWidth: parent ? parent.width : 0
    readonly property real viewportHeight: parent ? parent.height : 0
    readonly property real widthFraction: fullscreen ? 0.19 : 0.30
    readonly property real heightFraction: fullscreen ? 0.40 : 0.56
    readonly property real cardWidth: Math.min(viewportWidth * widthFraction,
                                               viewportHeight * heightFraction * 16 / 9)
    readonly property real cardHeight: cardWidth * 9 / 16
    readonly property real cardRadius: cardWidth * 0.035
    readonly property real pad: cardWidth * 0.055
    readonly property real baseBottomMargin: viewportHeight * 0.022
    // The controls sit 14 px above the bottom edge; leave a matching gap above
    // them so the card never covers the banner while it is shown.
    property real controlsLift: controlsVisible
        ? Math.max(0, controlsHeight + 14 + viewportHeight * 0.018
                      - baseBottomMargin)
        : 0

    width: cardWidth
    height: cardHeight
    anchors.right: parent.right
    anchors.bottom: parent.bottom
    anchors.rightMargin: viewportWidth * 0.016
    anchors.bottomMargin: baseBottomMargin + controlsLift
    Behavior on controlsLift {
        NumberAnimation {
            duration: Theme.animationsEnabled ? 180 : 0
            easing.type: Easing.OutCubic
        }
    }
    z: 16
    visible: false

    Rectangle {
        anchors.fill: parent
        radius: root.cardRadius
        color: Theme.surfaceRaised
    }

    Image {
        id: bgImage
        anchors.fill: parent
        source: root.thumbnail
        fillMode: Image.PreserveAspectCrop
        asynchronous: true
        mipmap: true
        visible: false
    }

    Item {
        id: maskItem
        anchors.fill: parent
        layer.enabled: true
        visible: false

        Rectangle {
            anchors.fill: parent
            radius: root.cardRadius
            color: "white"
        }
    }

    MultiEffect {
        anchors.fill: parent
        source: bgImage
        visible: root.thumbnail.length > 0 && bgImage.status === Image.Ready
        maskEnabled: true
        maskSource: maskItem
    }

    Rectangle {
        anchors.fill: parent
        radius: root.cardRadius
        gradient: Gradient {
            GradientStop { position: 0.0; color: Qt.rgba(0.03, 0.03, 0.06, 0.42) }
            GradientStop { position: 0.45; color: Qt.rgba(0.03, 0.03, 0.06, 0.68) }
            GradientStop { position: 1.0; color: Qt.rgba(0.02, 0.02, 0.04, 0.94) }
        }
    }

    // Swallow clicks/wheel over the card so they never reach the video's
    // click-to-pause or wheel-volume handlers underneath.
    MouseArea {
        anchors.fill: parent
        acceptedButtons: Qt.AllButtons
        hoverEnabled: true
        onWheel: function (wheel) { wheel.accepted = true }
        onClicked: {}
    }

    ColumnLayout {
        anchors.fill: parent
        anchors.margins: root.pad
        spacing: root.cardHeight * 0.022
        z: 1

        RowLayout {
            Layout.fillWidth: true
            spacing: root.cardWidth * 0.022

            Rectangle {
                Layout.preferredWidth: root.cardWidth * 0.022
                Layout.preferredHeight: root.cardWidth * 0.022
                radius: width / 2
                color: Theme.accent
            }
            Text {
                Layout.fillWidth: true
                text: "UP NEXT"
                color: Theme.accent
                font.pixelSize: root.cardWidth * 0.026
                font.bold: true
                font.letterSpacing: root.cardWidth * 0.0022
            }
        }

        Text {
            Layout.fillWidth: true
            text: root.episodeNumber > 0
                ? "Episode " + root.episodeNumber : "Next episode"
            color: "white"
            font.pixelSize: root.cardWidth * 0.055
            font.bold: true
            elide: Text.ElideRight
        }

        Text {
            Layout.fillWidth: true
            visible: root.episodeTitle.length > 0
            text: root.episodeTitle
            color: Qt.rgba(1, 1, 1, 0.82)
            font.pixelSize: root.cardWidth * 0.032
            wrapMode: Text.WordWrap
            maximumLineCount: 2
            elide: Text.ElideRight
        }

        Item { Layout.fillHeight: true }

        Text {
            Layout.fillWidth: true
            text: (root.autoNext ? "Next episode in " : "Ends in ")
                  + root.fmt(root.remainingSeconds)
            color: Qt.rgba(1, 1, 1, 0.78)
            font.pixelSize: root.cardWidth * 0.025
            font.family: "monospace"
            elide: Text.ElideRight
        }

        Rectangle {
            Layout.fillWidth: true
            Layout.preferredHeight: Math.max(1, root.cardHeight * 0.022)
            radius: height / 2
            color: Qt.rgba(1, 1, 1, 0.18)
            clip: true

            Rectangle {
                anchors.left: parent.left
                anchors.top: parent.top
                anchors.bottom: parent.bottom
                width: parent.width * Math.max(0, Math.min(1, root.progress))
                radius: parent.radius
                color: Theme.accent
            }
        }

        RowLayout {
            Layout.fillWidth: true
            spacing: root.cardWidth * 0.025

            Rectangle {
                Layout.fillWidth: true
                Layout.preferredHeight: root.cardHeight * 0.16
                radius: root.cardWidth * 0.022
                color: continueMouse.containsMouse ? Theme.accentHover : Theme.accent

                Row {
                    anchors.centerIn: parent
                    spacing: root.cardWidth * 0.012

                    Text {
                        text: "Play next"
                        color: "white"
                        font.pixelSize: root.cardWidth * 0.029
                        font.bold: true
                        anchors.verticalCenter: parent.verticalCenter
                    }
                    PlayerIcon {
                        kind: "next"
                        color: "white"
                        width: root.cardWidth * 0.030
                        height: root.cardWidth * 0.030
                        anchors.verticalCenter: parent.verticalCenter
                    }
                }

                // When auto-next is off there is no Cancel button, so this
                // single action is the only way forward and gets a soft pulse.
                Rectangle {
                    anchors.fill: parent
                    radius: parent.radius
                    color: "transparent"
                    border.width: Math.max(1, root.cardWidth * 0.004)
                    border.color: "white"
                    opacity: root.autoNext ? 0 : 0.2 + 0.55 * root.attention
                }

                MouseArea {
                    id: continueMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: root.continueRequested()
                }
            }

            Rectangle {
                Layout.fillWidth: true
                Layout.preferredHeight: root.cardHeight * 0.16
                radius: root.cardWidth * 0.022
                visible: root.autoNext
                color: cancelMouse.containsMouse ? Theme.glassFillHover : Theme.glassFillSubtle
                border.width: 1
                border.color: Theme.glassBorder

                Text {
                    anchors.centerIn: parent
                    text: "Cancel"
                    color: "white"
                    font.pixelSize: root.cardWidth * 0.029
                    font.bold: true
                }
                MouseArea {
                    id: cancelMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: root.cancelRequested()
                }
            }
        }
    }

    SequentialAnimation {
        running: root.visible && !root.autoNext
        loops: Animation.Infinite
        NumberAnimation {
            target: root
            property: "attention"
            from: 0
            to: 1
            duration: 850
            easing.type: Easing.InOutQuad
        }
        NumberAnimation {
            target: root
            property: "attention"
            from: 1
            to: 0
            duration: 850
            easing.type: Easing.InOutQuad
        }
    }

    Rectangle {
        anchors.fill: parent
        radius: root.cardRadius
        color: "transparent"
        border.width: Math.max(1, root.cardWidth * 0.004)
        border.color: Theme.glassBorder
    }
}
