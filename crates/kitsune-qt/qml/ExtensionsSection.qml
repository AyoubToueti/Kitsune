// The Settings card that lists sources and installs, toggles and removes them.
import QtQuick
import QtQuick.Layouts
import com.kitsune.app

Rectangle {
    id: section

    property var backend: null
    property var extensions: []
    property string error: ""
    property bool busy: false
    // The id whose Remove button is waiting for a second click.
    property string confirming: ""

    implicitHeight: column.implicitHeight + 28
    radius: 10
    color: "transparent"
    border.width: 1
    border.color: Theme.borderSubtle

    function run(action, id) {
        if (!backend || busy) return
        busy = true
        confirming = ""
        backend.extensionAction(action, id)
    }

    /// Show what is installed at once, then ask the index for what is new.
    function refresh() {
        if (!backend) return
        busy = false
        backend.extensionAction("list", "")
        run("refresh", "")
    }

    Connections {
        target: section.backend

        function onExtensionsReady(json) {
            const reply = JSON.parse(json)
            section.extensions = reply.extensions
            // Being offline or unpublished is not worth a warning unasked.
            section.error = reply.action === "refresh" ? "" : reply.error
            // `list` answers first; the check behind it is still running.
            if (reply.action !== "list") section.busy = false
        }
    }

    ColumnLayout {
        id: column
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.margins: 14
        spacing: 10

        RowLayout {
            Layout.fillWidth: true

            Text {
                Layout.fillWidth: true
                text: "EXTENSIONS"
                color: Theme.inkFaint
                font.pixelSize: 10
                font.bold: true
                font.letterSpacing: 1.2
            }
            ActionButton {
                label: section.busy ? "Working…" : "Check for updates"
                opacity: section.busy ? 0.5 : 1
                onActivated: section.run("check", "")
            }
        }

        Text {
            Layout.fillWidth: true
            text: "The sites Kitsune searches for releases."
            color: Theme.inkMuted
            font.pixelSize: 10
            wrapMode: Text.WordWrap
        }

        Text {
            Layout.fillWidth: true
            visible: section.error.length > 0
            text: section.error
            textFormat: Text.PlainText
            color: Theme.danger
            font.pixelSize: 11
            wrapMode: Text.WordWrap
        }

        Repeater {
            model: section.extensions

            delegate: RowLayout {
                id: row
                required property var modelData

                Layout.fillWidth: true
                spacing: 8

                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 2

                    Text {
                        Layout.fillWidth: true
                        text: row.modelData.name + (row.modelData.builtIn
                            ? "  ·  built in"
                            : (row.modelData.version ? "  ·  " + row.modelData.version : ""))
                        // Names and errors come from extensions.
                        textFormat: Text.PlainText
                        elide: Text.ElideRight
                        color: Theme.ink
                        font.pixelSize: 13
                        font.bold: true
                    }
                    Text {
                        Layout.fillWidth: true
                        text: row.modelData.hosts.join(", ")
                        textFormat: Text.PlainText
                        elide: Text.ElideRight
                        color: Theme.inkFaint
                        font.pixelSize: 10
                    }
                    Text {
                        Layout.fillWidth: true
                        visible: !!row.modelData.error
                        text: "Not loaded: " + (row.modelData.error || "").split("\n")[0]
                        textFormat: Text.PlainText
                        color: Theme.danger
                        font.pixelSize: 10
                        wrapMode: Text.Wrap
                    }
                }

                ActionButton {
                    visible: !!row.modelData.available
                    label: (row.modelData.installed ? "Update to " : "Install ")
                        + (row.modelData.available || "")
                    onActivated: section.run("install", row.modelData.id)
                }
                ActionButton {
                    visible: row.modelData.installed
                    quiet: true
                    tone: Theme.danger
                    label: section.confirming === row.modelData.id ? "Confirm remove" : "Remove"
                    onActivated: {
                        if (section.confirming === row.modelData.id)
                            section.run("remove", row.modelData.id)
                        else
                            section.confirming = row.modelData.id
                    }
                }
                ThemedSwitch {
                    visible: row.modelData.installed || row.modelData.builtIn
                    enabled: !section.busy
                    checked: row.modelData.enabled
                    onToggled: section.run(checked ? "enable" : "disable", row.modelData.id)
                }
            }
        }
    }
}
