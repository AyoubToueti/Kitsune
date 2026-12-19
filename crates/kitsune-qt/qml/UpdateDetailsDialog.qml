import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

Popup {
    id: dialog

    readonly property var update: UpdateStore.available
    property bool confirmingInstall: false

    parent: Overlay.overlay
    anchors.centerIn: parent
    width: Math.min(640, parent ? parent.width - 64 : 640)
    height: Math.min(700, parent ? parent.height - 80 : 700)
    modal: true
    focus: true
    padding: 0
    closePolicy: Popup.CloseOnEscape | Popup.CloseOnPressOutside

    function openForUpdate() {
        if (!UpdateStore.available) return
        confirmingInstall = false
        open()
    }

    function notesText() {
        if (!update) return ""
        if (update.notes && update.notes.length > 0) return update.notes
        return "No release notes were published for this version.\n"
            + "Open the release page for the full details."
    }

    function publishedText() {
        if (!update || !update.publishedAt) return ""
        const date = new Date(update.publishedAt)
        if (isNaN(date.getTime())) return update.publishedAt
        return "Published " + Qt.formatDate(date, "d MMM yyyy")
    }

    function sizeText() {
        if (!update || !update.asset || !update.asset.size) return ""
        return UpdateStore.formatBytes(update.asset.size)
    }

    function primaryText() {
        if (!UpdateStore.canSelfInstall()) return "Open release page"
        if (UpdateStore.downloaded) return "Install & restart"
        if (UpdateStore.downloading) return "Downloading…"
        return "Download update"
    }

    function primaryEnabled() {
        return update !== null && !UpdateStore.downloading
    }

    function primaryAction() {
        if (!update) return
        if (!UpdateStore.canSelfInstall()) {
            UpdateStore.openPage()
            return
        }
        if (UpdateStore.downloaded) {
            confirmingInstall = true
            return
        }
        UpdateStore.download()
    }

    function openLink(link) {
        if (!link || link.length === 0) return
        if (link.charAt(0) === "#") return
        if (link.indexOf("http://") === 0 || link.indexOf("https://") === 0) {
            Qt.openUrlExternally(link)
            return
        }
        if (link.charAt(0) === "/") {
            Qt.openUrlExternally("https://github.com" + link)
            return
        }
        Qt.openUrlExternally(link)
    }

    onOpened: confirmingInstall = false
    onClosed: confirmingInstall = false

    Connections {
        target: UpdateStore

        function onAvailableChanged() {
            if (!UpdateStore.available) dialog.close()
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

        Item {
            Layout.fillWidth: true
            Layout.preferredHeight: 82

            ColumnLayout {
                anchors.left: parent.left
                anchors.right: closeButton.left
                anchors.verticalCenter: parent.verticalCenter
                anchors.leftMargin: 24
                anchors.rightMargin: 12
                spacing: 4

                Text {
                    Layout.fillWidth: true
                    text: "Kitsune " + (dialog.update ? dialog.update.version : "") + " is available"
                    color: Theme.ink
                    font.pixelSize: 19
                    font.bold: true
                    elide: Text.ElideRight
                }

                Text {
                    Layout.fillWidth: true
                    text: "You are on " + UpdateStore.currentVersion
                        + (dialog.publishedText().length > 0 ? " · " + dialog.publishedText() : "")
                        + (dialog.sizeText().length > 0 ? " · " + dialog.sizeText() : "")
                    color: Theme.inkMuted
                    font.pixelSize: 11
                    elide: Text.ElideRight
                }
            }

            Rectangle {
                id: closeButton
                anchors.right: parent.right
                anchors.top: parent.top
                anchors.margins: 14
                width: 30
                height: 30
                radius: 15
                color: closeMouse.containsMouse ? Theme.surfaceHover : "transparent"

                Text {
                    anchors.centerIn: parent
                    text: "\u00d7"
                    color: closeMouse.containsMouse ? Theme.ink : Theme.inkMuted
                    font.pixelSize: 18
                }

                MouseArea {
                    id: closeMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: dialog.close()
                }
            }
        }

        Rectangle {
            Layout.fillWidth: true
            Layout.preferredHeight: 1
            color: Theme.borderSubtle
        }

        ScrollView {
            id: notesScroll
            Layout.fillWidth: true
            Layout.fillHeight: true
            Layout.leftMargin: 24
            Layout.rightMargin: 24
            Layout.topMargin: 14
            Layout.bottomMargin: 8
            clip: true
            ScrollBar.vertical.policy: ScrollBar.AlwaysOff
            ScrollBar.horizontal.policy: ScrollBar.AlwaysOff

            Text {
                id: notesText
                width: notesScroll.availableWidth
                text: dialog.notesText()
                textFormat: Text.MarkdownText
                color: Theme.inkMuted
                linkColor: notesText.hoveredLink.length > 0
                    ? Qt.darker(Theme.accent, 1.25)
                    : Theme.accent
                font.pixelSize: 12
                lineHeight: 1.35
                wrapMode: Text.WordWrap

                HoverHandler {
                    cursorShape: notesText.hoveredLink.length > 0
                        ? Qt.PointingHandCursor
                        : Qt.ArrowCursor
                }

                onLinkActivated: function(link) {
                    dialog.openLink(link)
                }
            }
        }

        Rectangle {
            Layout.fillWidth: true
            Layout.preferredHeight: 1
            color: Theme.borderSubtle
        }

        ColumnLayout {
            Layout.fillWidth: true
            Layout.margins: 20
            spacing: 10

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
                visible: !dialog.confirmingInstall
                spacing: 8

                Rectangle {
                    width: 154
                    height: 32
                    radius: 8
                    color: primaryMouse.containsMouse && dialog.primaryEnabled()
                        ? Theme.accentHover : Theme.accent
                    opacity: dialog.primaryEnabled() ? 1 : 0.5

                    Text {
                        anchors.centerIn: parent
                        text: dialog.primaryText()
                        color: "white"
                        font.pixelSize: 11
                        font.bold: true
                    }

                    MouseArea {
                        id: primaryMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        enabled: dialog.primaryEnabled()
                        cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
                        onClicked: dialog.primaryAction()
                    }
                }

                Rectangle {
                    width: 120
                    height: 32
                    radius: 8
                    visible: UpdateStore.canSelfInstall()
                    color: githubMouse.containsMouse ? Theme.surfaceHover : "transparent"
                    border.width: 1
                    border.color: githubMouse.containsMouse ? Theme.accent : Theme.borderSubtle

                    Text {
                        anchors.centerIn: parent
                        text: "View on GitHub"
                        color: Theme.ink
                        font.pixelSize: 11
                    }

                    MouseArea {
                        id: githubMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: UpdateStore.openPage()
                    }
                }

                Item { Layout.fillWidth: true }

                Rectangle {
                    width: 82
                    height: 32
                    radius: 8
                    color: closeFooterMouse.containsMouse ? Theme.surfaceHover : "transparent"
                    border.width: 1
                    border.color: Theme.borderSubtle

                    Text {
                        anchors.centerIn: parent
                        text: "Close"
                        color: Theme.ink
                        font.pixelSize: 11
                    }

                    MouseArea {
                        id: closeFooterMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: dialog.close()
                    }
                }
            }

            Rectangle {
                Layout.fillWidth: true
                Layout.preferredHeight: confirmCol.implicitHeight + 24
                visible: dialog.confirmingInstall
                radius: 10
                color: Theme.surface
                border.width: 1
                border.color: Theme.borderSubtle

                ColumnLayout {
                    id: confirmCol
                    anchors.fill: parent
                    anchors.margins: 12
                    spacing: 8

                    Text {
                        Layout.fillWidth: true
                        text: "Install " + (dialog.update ? dialog.update.version : "update") + "?"
                        color: Theme.ink
                        font.pixelSize: 14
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

                    RowLayout {
                        Layout.fillWidth: true
                        spacing: 8

                        Item { Layout.fillWidth: true }

                        Rectangle {
                            width: 82
                            height: 30
                            radius: 8
                            color: cancelInstallMouse.containsMouse
                                ? Theme.surfaceHover : "transparent"
                            border.width: 1
                            border.color: Theme.borderSubtle

                            Text {
                                anchors.centerIn: parent
                                text: "Cancel"
                                color: Theme.ink
                                font.pixelSize: 11
                            }

                            MouseArea {
                                id: cancelInstallMouse
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: dialog.confirmingInstall = false
                            }
                        }

                        Rectangle {
                            width: 136
                            height: 30
                            radius: 8
                            color: confirmInstallMouse.containsMouse
                                ? Theme.accentHover : Theme.accent

                            Text {
                                anchors.centerIn: parent
                                text: "Install & restart"
                                color: "white"
                                font.pixelSize: 11
                                font.bold: true
                            }

                            MouseArea {
                                id: confirmInstallMouse
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: {
                                    dialog.confirmingInstall = false
                                    UpdateStore.install()
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
