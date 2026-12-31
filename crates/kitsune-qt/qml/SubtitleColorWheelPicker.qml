// A modal colour picker with an HSV wheel, brightness slider, hex field
// and optional preset swatches. Used by ColorSwatchRow in PlayerSettings.
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

Popup {
    id: root

    /// Initial colour (also the value used to reset state when reopened).
    property string value: "#FFFFFF"
    /// Optional quick-pick swatches, e.g. SubtitleStyle.textColors.
    property var presets: []
    signal accepted(string color)

    // Internal HSV state. Hue is degrees 0-360, the rest 0-1.
    property real hue: 0
    property real saturation: 0
    property real brightness: 1
    property string workingColor: "#FFFFFF"

    // ---- Colour math -------------------------------------------------
    function _toHex2(n) {
        const s = Math.round(n).toString(16).toUpperCase()
        return s.length < 2 ? "0" + s : s
    }

    function _hexToRgb(hex) {
        if (typeof hex !== "string") return null
        const raw = hex.trim()
        if (!/^#[0-9a-fA-F]{6}$/.test(raw)) return null
        return [
            parseInt(raw.slice(1, 3), 16),
            parseInt(raw.slice(3, 5), 16),
            parseInt(raw.slice(5, 7), 16)
        ]
    }

    function _rgbToHsv(r, g, b) {
        r /= 255; g /= 255; b /= 255
        const max = Math.max(r, g, b)
        const min = Math.min(r, g, b)
        const d = max - min
        let h = 0
        if (d !== 0) {
            if (max === r) h = ((g - b) / d) % 6
            else if (max === g) h = (b - r) / d + 2
            else h = (r - g) / d + 4
            h *= 60
            if (h < 0) h += 360
        }
        const s = max === 0 ? 0 : d / max
        return [h, s, max]
    }

    function _hsvToRgb(h, s, v) {
        const c = v * s
        const x = c * (1 - Math.abs(((h / 60) % 2) - 1))
        const m = v - c
        let r = 0, g = 0, b = 0
        if (h < 60)       { r = c; g = x; }
        else if (h < 120) { r = x; g = c; }
        else if (h < 180) { g = c; b = x; }
        else if (h < 240) { g = x; b = c; }
        else if (h < 300) { r = x; b = c; }
        else              { r = c; b = x; }
        return [
            Math.round((r + m) * 255),
            Math.round((g + m) * 255),
            Math.round((b + m) * 255)
        ]
    }

    function _hsvToHex(h, s, v) {
        const rgb = _hsvToRgb(h, s, v)
        return "#" + _toHex2(rgb[0]) + _toHex2(rgb[1]) + _toHex2(rgb[2])
    }

    function setFromHex(hex) {
        const rgb = _hexToRgb(hex)
        if (!rgb) return
        const hsv = _rgbToHsv(rgb[0], rgb[1], rgb[2])
        hue = hsv[0]
        saturation = hsv[1]
        brightness = hsv[2]
        workingColor = _hsvToHex(hue, saturation, brightness)
    }

    function _handleWheel(mx, my, w, h) {
        const cx = w / 2
        const cy = h / 2
        const dx = mx - cx
        const dy = my - cy
        const dist = Math.sqrt(dx * dx + dy * dy)
        const radius = Math.min(w, h) / 2 - 2
        saturation = Math.min(1, dist / radius)
        let hu = Math.atan2(-dy, dx) * 180 / Math.PI
        if (hu < 0) hu += 360
        hue = hu
        workingColor = _hsvToHex(hue, saturation, brightness)
    }

    onVisibleChanged: {
        if (visible) {
            wheelCanvas.requestPaint()
            Qt.callLater(wheelCanvas.requestPaint)
        }
    }
    onOpened: {
        setFromHex(value)
        wheelCanvas.requestPaint()
        Qt.callLater(wheelCanvas.requestPaint)
    }

    modal: true
    focus: true
    closePolicy: Popup.CloseOnEscape | Popup.CloseOnPressOutside
    parent: Overlay.overlay
    anchors.centerIn: parent
    width: Math.min(340, parent ? parent.width - 40 : 340)
    implicitWidth: 340
    implicitHeight: contentColumn.implicitHeight + topPadding + bottomPadding
    padding: 18

    // Opaque version of Theme.playerPanel so the card behind never bleeds
    // through and distorts the colours being picked.
    background: Rectangle {
        radius: 16
        color: Qt.rgba(Theme.playerPanel.r,
                       Theme.playerPanel.g,
                       Theme.playerPanel.b, 1.0)
        border.width: 1
        border.color: Theme.playerLine
    }

    contentItem: ColumnLayout {
        id: contentColumn
        spacing: 14

        // Header -----------------------------------------------------
        RowLayout {
            Layout.fillWidth: true
            Text {
                Layout.fillWidth: true
                text: "Pick a colour"
                color: Theme.onArtwork
                font.pixelSize: 13
                font.bold: true
            }
            Rectangle {
                width: 26; height: 26; radius: 13
                color: closeMouse.containsMouse ? Theme.playerHover : "transparent"
                Text {
                    anchors.centerIn: parent
                    text: "×"
                    color: Theme.onArtwork
                    font.pixelSize: 18
                }
                MouseArea {
                    id: closeMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: root.close()
                }
            }
        }

        // Wheel ------------------------------------------------------
        Item {
            id: wheelWrap
            Layout.alignment: Qt.AlignHCenter
            Layout.preferredWidth: 240
            Layout.preferredHeight: 240

            Canvas {
                id: wheelCanvas
                anchors.fill: parent
                antialiasing: true
                renderStrategy: Canvas.Immediate

                function draw() {
                    if (width <= 0 || height <= 0) return
                    const ctx = getContext("2d")
                    const W = width
                    const H = height
                    const cx = W / 2
                    const cy = H / 2
                    const R = Math.min(W, H) / 2 - 1

                    ctx.clearRect(0, 0, W, H)

                    ctx.save()
                    ctx.beginPath()
                    ctx.arc(cx, cy, R, 0, Math.PI * 2)
                    ctx.clip()

                    // 120 hue sectors (3 degrees each), drawn counter-clockwise
                    // in screen space so hue 0 is at +X and hue 90 is up.
                    const slices = 120
                    const step = 2 * Math.PI / slices
                    for (let i = 0; i < slices; i++) {
                        const hueDeg = i * (360 / slices)
                        const a0 = -(i + 1) * step
                        const a1 = -i * step + 0.002 // tiny overlap, no seams
                        ctx.beginPath()
                        ctx.moveTo(cx, cy)
                        ctx.arc(cx, cy, R, a0, a1)
                        ctx.closePath()
                        ctx.fillStyle = root._hsvToHex(hueDeg, 1, 1)
                        ctx.fill()
                    }

                    // White radial overlay: saturation 0 at centre -> 1 at edge.
                    const g = ctx.createRadialGradient(cx, cy, 0, cx, cy, R)
                    g.addColorStop(0, "#FFFFFFFF")
                    g.addColorStop(1, "#00FFFFFF")
                    ctx.fillStyle = g
                    ctx.beginPath()
                    ctx.arc(cx, cy, R, 0, Math.PI * 2)
                    ctx.fill()

                    ctx.restore()
                }

                onPaint: draw()
                onWidthChanged: requestPaint()
                onHeightChanged: requestPaint()
            }

            // Selection marker. Minus on Y because QML y grows down.
            Rectangle {
                width: 18; height: 18; radius: 9
                color: "transparent"
                border.width: 2
                border.color: "white"
                x: wheelWrap.width / 2
                   + Math.cos(root.hue * Math.PI / 180)
                     * root.saturation * (wheelWrap.width / 2 - 2)
                   - width / 2
                y: wheelWrap.height / 2
                   - Math.sin(root.hue * Math.PI / 180)
                     * root.saturation * (wheelWrap.height / 2 - 2)
                   - height / 2
            }

            MouseArea {
                anchors.fill: parent
                onPressed: (mouse) => root._handleWheel(
                    mouse.x, mouse.y, wheelWrap.width, wheelWrap.height)
                onPositionChanged: (mouse) => {
                    if (pressed) root._handleWheel(
                        mouse.x, mouse.y, wheelWrap.width, wheelWrap.height)
                }
            }
        }

        // Brightness -------------------------------------------------
        RowLayout {
            Layout.fillWidth: true
            spacing: 10

            Text {
                text: "Brightness"
                color: Theme.onArtworkMuted
                font.pixelSize: 11
            }

            Item {
                Layout.fillWidth: true
                implicitHeight: 22

                Rectangle {
                    id: brightTrack
                    anchors.verticalCenter: parent.verticalCenter
                    width: parent.width
                    height: 12
                    radius: 6
                    border.width: 1
                    border.color: Theme.playerLine
                    gradient: Gradient {
                        orientation: Gradient.Horizontal
                        GradientStop { position: 0.0; color: "#000000" }
                        GradientStop {
                            position: 1.0
                            color: root._hsvToHex(
                                root.hue, root.saturation, 1)
                        }
                    }
                }

                Rectangle {
                    id: brightThumb
                    width: 16; height: 16; radius: 8
                    color: root.workingColor
                    border.width: 2
                    border.color: Theme.playerPanel
                    anchors.verticalCenter: parent.verticalCenter
                    x: Math.max(0, Math.min(parent.width - width,
                        root.brightness * parent.width - width / 2))
                }

                MouseArea {
                    anchors.fill: parent
                    onPressed: (mouse) => {
                        root.brightness = Math.max(0, Math.min(1, mouse.x / width))
                        root.workingColor = root._hsvToHex(
                            root.hue, root.saturation, root.brightness)
                    }
                    onPositionChanged: (mouse) => {
                        if (pressed) {
                            root.brightness = Math.max(0, Math.min(1, mouse.x / width))
                            root.workingColor = root._hsvToHex(
                                root.hue, root.saturation, root.brightness)
                        }
                    }
                }
            }
        }

        // Hex + preview ----------------------------------------------
        RowLayout {
            Layout.fillWidth: true
            spacing: 8

            Text {
                text: "Hex"
                color: Theme.onArtworkMuted
                font.pixelSize: 11
            }

            TextField {
                id: hexField
                Layout.fillWidth: true
                color: Theme.onArtwork
                font.pixelSize: 12
                font.family: "monospace"
                selectByMouse: true
                placeholderText: "#RRGGBB"
                placeholderTextColor: Theme.onArtworkFaint
                validator: RegularExpressionValidator {
                    regularExpression: /^#?[0-9a-fA-F]{0,6}$/
                }
                background: Rectangle {
                    radius: 8
                    color: Theme.playerFill
                    border.width: hexField.activeFocus ? 1 : 0
                    border.color: Theme.accent
                }
                Binding on text {
                    when: !hexField.activeFocus
                    value: root.workingColor
                    restoreMode: Binding.RestoreNone
                }
                onEditingFinished: {
                    let v = text.trim()
                    if (!v.startsWith("#")) v = "#" + v
                    const rgb = root._hexToRgb(v)
                    if (rgb) root.setFromHex(v)
                    else text = root.workingColor
                }
            }

            Rectangle {
                width: 32; height: 32; radius: 8
                color: root.workingColor
                border.width: 1
                border.color: Theme.playerLine
            }
        }

        // Presets ----------------------------------------------------
        ColumnLayout {
            Layout.fillWidth: true
            spacing: 6
            visible: root.presets.length > 0

            Text {
                text: "Presets"
                color: Theme.onArtworkMuted
                font.pixelSize: 11
            }
            Flow {
                Layout.fillWidth: true
                spacing: 6
                Repeater {
                    model: root.presets
                    delegate: Rectangle {
                        required property string modelData
                        readonly property bool active:
                            root.workingColor.toUpperCase()
                            === modelData.toUpperCase()
                        width: 24; height: 24; radius: 12
                        color: modelData
                        border.width: active ? 2 : 1
                        border.color: active ? Theme.accent : Theme.playerLine
                        MouseArea {
                            anchors.fill: parent
                            cursorShape: Qt.PointingHandCursor
                            onClicked: root.setFromHex(modelData)
                        }
                    }
                }
            }
        }

        // Actions ----------------------------------------------------
        RowLayout {
            Layout.fillWidth: true
            spacing: 8
            Item { Layout.fillWidth: true }

            Rectangle {
                width: cancelLabel.implicitWidth + 22
                height: 30; radius: 9
                color: cancelMouse.containsMouse ? Theme.playerHover : Theme.playerFill
                Text {
                    id: cancelLabel
                    anchors.centerIn: parent
                    text: "Cancel"
                    color: Theme.onArtwork
                    font.pixelSize: 11
                }
                MouseArea {
                    id: cancelMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: root.close()
                }
            }

            Rectangle {
                width: applyLabel.implicitWidth + 22
                height: 30; radius: 9
                color: applyMouse.containsMouse ? Theme.accentHover : Theme.accent
                Text {
                    id: applyLabel
                    anchors.centerIn: parent
                    text: "Apply"
                    color: "white"
                    font.pixelSize: 11
                    font.bold: true
                }
                MouseArea {
                    id: applyMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: {
                        const chosen = root.workingColor
                        root.close()
                        // Emit after this modal popup has closed so another
                        // popup (the Force-theme warning) can open cleanly.
                        Qt.callLater(() => root.accepted(chosen))
                    }
                }
            }
        }
    }
}