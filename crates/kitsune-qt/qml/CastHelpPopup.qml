import QtQuick
import QtQuick.Controls

Popup {
    id: popup

    property var backend: null
    property var initialInfo: null
    property bool loading: false
    property string loadError: ""
    property string summary: ""
    property string lanIp: ""
    property int portStart: 0
    property int portEnd: 0
    property string testUrl: ""
    property var commands: []
    property bool searching: false
    property bool searched: false
    property var devices: []
    property string searchError: ""

    parent: Overlay.overlay
    anchors.centerIn: parent
    width: Math.min(540, parent ? parent.width - 48 : 540)
    height: Math.min(helpColumn.implicitHeight + 32, parent ? parent.height - 48 : 640)
    modal: true
    focus: true
    padding: 0
    closePolicy: Popup.CloseOnEscape | Popup.CloseOnPressOutside

    function hasHelp(info) {
        if (!info) return false
        if (info.help && info.help.commands && info.help.commands.length > 0) return true
        return !!(info.commands && info.commands.length > 0)
    }

    function applyInfo(info) {
        const help = info && info.help ? info.help : null
        const fallbackCommands = info && info.commands ? info.commands : []
        summary = info && info.summary
                ? info.summary
                : (help && help.summary ? help.summary : "")
        lanIp = info && info.lanIp ? info.lanIp : ""
        portStart = info && info.portStart !== undefined
                ? info.portStart : (info && info.port !== undefined ? info.port : 0)
        portEnd = info && info.portEnd !== undefined
                ? info.portEnd : portStart
        testUrl = info && info.testUrl
                ? info.testUrl
                : (help && help.testUrl ? help.testUrl : "")
        commands = help && help.commands && help.commands.length > 0
                ? help.commands : fallbackCommands
    }

    function clearInfo() {
        loading = false
        loadError = ""
        summary = ""
        lanIp = ""
        portStart = 0
        portEnd = 0
        testUrl = ""
        commands = []
        searching = false
        searched = false
        devices = []
        searchError = ""
    }

    function openFor(info) {
        initialInfo = info || null
        clearInfo()
        open()
    }

    function rangeText() {
        if (portStart <= 0 || portEnd <= 0) return "Cast port: temporary, shown in the Cast menu after a cast starts."
        if (portEnd > portStart) return "Cast ports: " + portStart + "-" + portEnd
        return "Cast port: " + portStart
    }

    function search() {
        if (!backend || searching) return
        searching = true
        searched = false
        devices = []
        searchError = ""
        backend.discoverCastDevices()
    }

    onOpened: {
        if (initialInfo && hasHelp(initialInfo)) {
            applyInfo(initialInfo)
            loading = false
        } else if (backend) {
            loading = true
            loadError = ""
            backend.getCastHelp()
        } else {
            loading = false
            loadError = "Cast help is unavailable."
        }
    }

    onClosed: {
        searching = false
    }

    Connections {
        target: popup.backend

        function onCastHelpReady(json) {
            if (!popup.opened || !popup.loading) return
            popup.loading = false
            try {
                popup.applyInfo(JSON.parse(json) || {})
            } catch (e) {
                popup.loadError = "Could not read the cast help details."
            }
        }

        function onCastDevicesReady(json) {
            if (!popup.opened || !popup.searching) return
            try {
                popup.devices = JSON.parse(json) || []
            } catch (e) {
                popup.devices = []
                popup.searchError = "Could not read the renderer list."
            }
        }

        function onCastDiscoveryFinished() {
            if (!popup.opened || !popup.searching) return
            popup.searching = false
            popup.searched = true
        }

        function onCastDiscoveryFailed(message) {
            if (!popup.opened || !popup.searching) return
            popup.searching = false
            popup.searched = true
            popup.devices = []
            popup.searchError = message
        }
    }

    background: GlassPanel {
        strong: true
        radius: 14
    }

    contentItem: Flickable {
        id: helpFlick
        width: popup.availableWidth
        height: popup.availableHeight
        contentWidth: width
        contentHeight: helpColumn.implicitHeight + 32
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

        Column {
            id: helpColumn
            x: 16
            y: 16
            width: helpFlick.width - 32
            spacing: 10

            Item {
                width: parent.width
                height: 26

                Text {
                    anchors.left: parent.left
                    anchors.verticalCenter: parent.verticalCenter
                    text: "Cast help"
                    color: Theme.ink
                    font.pixelSize: 15
                    font.bold: true
                }

                Text {
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    text: "Close"
                    color: closeMouse.containsMouse ? Theme.accent : Theme.inkMuted
                    font.pixelSize: 11

                    MouseArea {
                        id: closeMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: popup.close()
                    }
                }
            }

            Text {
                visible: popup.loading
                text: "Reading the network and firewall details..."
                color: Theme.inkMuted
                font.pixelSize: 11
            }

            Text {
                visible: popup.loadError.length > 0
                width: parent.width
                text: popup.loadError
                color: Theme.danger
                font.pixelSize: 11
                wrapMode: Text.WordWrap
            }

            Text {
                visible: popup.summary.length > 0
                width: parent.width
                text: popup.summary
                color: Theme.inkMuted
                font.pixelSize: 11
                wrapMode: Text.WordWrap
            }

            Text {
                width: parent.width
                text: "1. Put the TV, renderer, or Chromecast and this computer on the same Wi-Fi or LAN. "
                    + "Guest networks and client isolation block discovery."
                color: Theme.ink
                font.pixelSize: 11
                wrapMode: Text.WordWrap
            }

            Text {
                width: parent.width
                text: "2. Turn on DLNA/UPnP in the TV settings, or keep the Chromecast powered "
                    + "and connected to the same network."
                color: Theme.ink
                font.pixelSize: 11
                wrapMode: Text.WordWrap
            }

            Text {
                width: parent.width
                text: "3. Allow Kitsune through this computer's firewall. The cast ports, "
                    + "SSDP and mDNS discovery traffic are below."
                color: Theme.ink
                font.pixelSize: 11
                wrapMode: Text.WordWrap
            }

            Text {
                visible: !popup.loading
                width: parent.width
                text: (popup.lanIp.length > 0 ? "This computer: " + popup.lanIp + "\n" : "")
                    + popup.rangeText()
                color: Theme.inkMuted
                font.pixelSize: 10
                wrapMode: Text.WordWrap
            }

            Column {
                visible: popup.commands.length > 0
                width: parent.width
                spacing: 7

                Repeater {
                    model: popup.commands
                    delegate: Column {
                        required property var modelData
                        width: helpColumn.width
                        spacing: 2

                        Text {
                            text: modelData.label
                            color: Theme.ink
                            font.pixelSize: 10
                            font.bold: true
                        }
                        TextEdit {
                            width: helpColumn.width
                            text: modelData.command
                            readOnly: true
                            selectByMouse: true
                            wrapMode: TextEdit.WrapAnywhere
                            color: Theme.inkMuted
                            font.pixelSize: 9
                            font.family: "monospace"
                            height: contentHeight
                        }
                        Text {
                            visible: modelData.note.length > 0
                            width: helpColumn.width
                            text: modelData.note
                            color: Theme.inkFaint
                            font.pixelSize: 9
                            wrapMode: Text.WordWrap
                        }
                    }
                }
            }

            Column {
                visible: popup.testUrl.length > 0
                width: parent.width
                spacing: 3

                Text {
                    text: "Test URL"
                    color: Theme.ink
                    font.pixelSize: 10
                    font.bold: true
                }
                TextEdit {
                    width: parent.width
                    text: popup.testUrl
                    readOnly: true
                    selectByMouse: true
                    wrapMode: TextEdit.WrapAnywhere
                    color: Theme.inkMuted
                    font.pixelSize: 9
                    font.family: "monospace"
                    height: contentHeight
                }
                Text {
                    text: "Open this from the renderer's network to prove the bridge is reachable."
                    color: Theme.inkFaint
                    font.pixelSize: 9
                    wrapMode: Text.WordWrap
                    width: parent.width
                }
            }

            Text {
                width: parent.width
                text: "4. After changing the firewall, search again here to test discovery. "
                    + "If discovery is still blocked, use OR CONNECT BY URL in the player Cast menu "
                    + "with the renderer's description URL or chromecast://host:8009."
                color: Theme.ink
                font.pixelSize: 11
                wrapMode: Text.WordWrap
            }

            Rectangle {
                width: 170
                height: 32
                radius: 8
                color: searchMouse.containsMouse && !popup.searching
                        ? Theme.surfaceHover : Theme.surface
                border.width: 1
                border.color: popup.searching ? Theme.borderSubtle : Theme.accent

                Text {
                    anchors.centerIn: parent
                    text: popup.searching ? "Searching..." : "Search for devices"
                    color: popup.searching ? Theme.inkFaint : Theme.accent
                    font.pixelSize: 11
                    font.bold: true
                }

                MouseArea {
                    id: searchMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    enabled: !popup.searching
                    cursorShape: Qt.PointingHandCursor
                    onClicked: popup.search()
                }
            }

            Text {
                visible: popup.searchError.length > 0
                width: parent.width
                text: popup.searchError
                color: Theme.danger
                font.pixelSize: 10
                wrapMode: Text.WordWrap
            }

            Column {
                visible: popup.searched || popup.devices.length > 0
                width: parent.width
                spacing: 4

                Text {
                    visible: popup.searched
                    width: parent.width
                    text: popup.devices.length > 0
                            ? "Found " + popup.devices.length + " device(s). Close this and use the player Cast menu."
                            : "No devices found yet. Recheck the steps above and search again."
                    color: popup.devices.length > 0 ? Theme.accent : Theme.inkMuted
                    font.pixelSize: 10
                    font.bold: popup.devices.length > 0
                    wrapMode: Text.WordWrap
                }

                Repeater {
                    model: popup.devices
                    delegate: Text {
                        required property var modelData
                        width: helpColumn.width
                        text: "\u2022 " + modelData.name + "  \u00b7  "
                              + (modelData.protocol === "chromecast" ? "Chromecast" : "DLNA")
                        color: Theme.ink
                        font.pixelSize: 10
                        elide: Text.ElideRight
                    }
                }
            }

            Item { width: 1; height: 4 }
        }
    }
}
