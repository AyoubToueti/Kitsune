// Subtitle theme defaults and value normalisation.
//
// Shared by the player modal (which applies the style to mpv) and Player
// settings (which edits it). Keeping the canonical shape here means a saved
// style is always complete even when a hand-edited settings file is missing
// fields. The defaults mirror mpv's plain-subtitle defaults (sub-font,
// sub-scale, sub-color, sub-outline-size, sub-margin-x, ...); styled ASS
// tracks keep their release styling until Force theme is enabled.
pragma Singleton
import QtQuick

QtObject {
    id: sub

    readonly property var defaults: ({
        "fontFamily": "sans-serif",
        "scale": 1.0,
        "bold": false,
        "italic": false,
        "spacing": 0.0,
        "opacity": 1.0,
        "color": "#FFFFFF",
        "outlineColor": "#000000",
        "outlineSize": 1.65,
        "shadowColor": "#000000",
        "shadowSize": 0.0,
        "boxEnabled": false,
        "boxOpacity": 0.55,
        "position": "bottom",
        "positionOffset": 0.0,
        "alignX": "center",
        "marginX": 19.0,
        "forceAss": false
    })

    readonly property var positions: ["bottom", "lower", "middle", "top"]
    readonly property var alignments: ["left", "center", "right"]
    readonly property var fontChoices: [
        { "value": "sans-serif", "label": "Sans" },
        { "value": "serif", "label": "Serif" },
        { "value": "monospace", "label": "Mono" },
        { "value": "Arial", "label": "Arial" },
        { "value": "Verdana", "label": "Verdana" },
        { "value": "Georgia", "label": "Georgia" }
    ]
    readonly property var textColors: [
        "#FFFFFF", "#FFE45C", "#7FE7FF", "#9BFF9B",
        "#FF9ED2", "#FFB26B", "#E0E0E0"
    ]
    readonly property var borderColors: [
        "#000000", "#1F1F1F", "#3B3B3B", "#FFFFFF",
        "#5A2A2A", "#2A3B5A", "#2A5A3B"
    ]

    function clamp(v, lo, hi) {
        return Math.max(lo, Math.min(hi, v))
    }

    function numberOr(value, fallback) {
        const n = Number(value)
        return isFinite(n) ? n : fallback
    }

    function hexColor(value, fallback) {
        if (typeof value !== "string") return fallback
        const raw = value.trim()
        return /^#[0-9a-fA-F]{6}$/.test(raw) ? raw.toUpperCase() : fallback
    }

    /// Complete, clamped style object. Accepts null/partial/old settings.
    function normalize(raw) {
        const d = sub.defaults
        const s = (raw && typeof raw === "object") ? raw : ({})
        const font = (typeof s.fontFamily === "string"
            && s.fontFamily.trim().length > 0)
            ? s.fontFamily.trim() : d.fontFamily
        return {
            "fontFamily": font,
            "scale": clamp(numberOr(s.scale, d.scale), 0.5, 3.0),
            "bold": s.bold === true,
            "italic": s.italic === true,
            "spacing": clamp(numberOr(s.spacing, d.spacing), -2.0, 10.0),
            "opacity": clamp(numberOr(s.opacity, d.opacity), 0.1, 1.0),
            "color": hexColor(s.color, d.color),
            "outlineColor": hexColor(s.outlineColor, d.outlineColor),
            "outlineSize": clamp(numberOr(s.outlineSize, d.outlineSize), 0.0, 10.0),
            "shadowColor": hexColor(s.shadowColor, d.shadowColor),
            "shadowSize": clamp(numberOr(s.shadowSize, d.shadowSize), 0.0, 12.0),
            "boxEnabled": s.boxEnabled === true,
            "boxOpacity": clamp(numberOr(s.boxOpacity, d.boxOpacity), 0.0, 1.0),
            "position": sub.positions.indexOf(s.position) >= 0
                ? s.position : d.position,
            "positionOffset": clamp(
                numberOr(s.positionOffset, d.positionOffset), -30.0, 30.0),
            "alignX": sub.alignments.indexOf(s.alignX) >= 0
                ? s.alignX : d.alignX,
            "marginX": clamp(numberOr(s.marginX, d.marginX), 0.0, 300.0),
            "forceAss": s.forceAss === true
        }
    }

    /// mpv colour syntax: `#AARRGGBB`, alpha first.
    function mpvColor(value, alpha) {
        const rgb = sub.hexColor(value, "#FFFFFF").slice(1)
        const a = Math.round(sub.clamp(numberOr(alpha, 1.0), 0.0, 1.0) * 255)
        const h = a.toString(16).toUpperCase()
        return "#" + (h.length < 2 ? "0" + h : h) + rgb
    }

    /// QML colour string with an opacity alpha (Qt also uses `#AARRGGBB`).
    function qmlColor(value, alpha) {
        return sub.mpvColor(value, alpha)
    }

    /// Vertical `sub-pos` value for a style and the player's control-bar lift.
    function subPos(style, lift) {
        const s = sub.normalize(style)
        const bases = { "top": 10, "middle": 50, "lower": 85, "bottom": 100 }
        const base = bases[s.position] !== undefined ? bases[s.position] : 100
        const barLift = base >= 70 ? numberOr(lift, 0) : 0
        return Math.round(clamp(base - s.positionOffset - barLift, 0, 130))
    }
}
