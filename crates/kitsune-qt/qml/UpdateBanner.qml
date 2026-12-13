// A small notice that a newer release exists.
//
// Deliberately not a modal: the reader may be in the middle of something.
// Reviewing dismisses the notice and opens the release-details popup.
import QtQuick
import QtQuick.Layouts

Rectangle {
    id: banner

    signal reviewRequested()

    visible: UpdateStore.available !== null && !UpdateStore.dismissed
    implicitWidth: 380
    implicitHeight: content.implicitHeight + 28
    radius: 12
    color: Theme.surfaceRaised
    border.width: 1
    border.color: Theme.accent

    ColumnLayout {
        id: content
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.margins: 14
        spacing: 8

        RowLayout {
            Layout.fillWidth: true

            Text {
                Layout.fillWidth: true
                text: "Kitsune " + (UpdateStore.available ? UpdateStore.available.version : "")
                    + " is available"
                color: Theme.ink
                font.pixelSize: 13
                font.bold: true
                elide: Text.ElideRight
            }

            Text {
                text: "Later"
                color: laterMouse.containsMouse ? Theme.accent : Theme.inkMuted
                font.pixelSize: 11

                MouseArea {
                    id: laterMouse
                    anchors.fill: parent
                    anchors.margins: -6
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: UpdateStore.dismiss()
                }
            }
        }

        Text {
            Layout.fillWidth: true
            text: "You are on " + UpdateStore.currentVersion
                + ". See what's new, then download and install it."
            color: Theme.inkMuted
            font.pixelSize: 11
            wrapMode: Text.WordWrap
        }

        Rectangle {
            Layout.preferredWidth: 130
            Layout.preferredHeight: 30
            radius: 8
            color: reviewMouse.containsMouse ? Theme.accentHover : Theme.accent

            Text {
                anchors.centerIn: parent
                text: "Review update"
                color: "white"
                font.pixelSize: 11
                font.bold: true
            }

            MouseArea {
                id: reviewMouse
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: banner.reviewRequested()
            }
        }
    }
}
