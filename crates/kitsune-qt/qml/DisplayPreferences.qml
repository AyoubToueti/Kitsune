// Display preferences shared by pages and pushed from the settings store.
//
// Theme and title language already have their own singletons; this one covers
// the detail-page presentation flags that do not fit either of those. Every
// open page reads the property directly, so saving in Settings updates it
// without per-page signal plumbing.
pragma Singleton
import QtQuick

QtObject {
    id: prefs

    /// Whether the episode loading screen may show transparent anime title logos.
    ///
    /// Defaults to on, matching Settings. When off (or when a work has no
    /// logo), loading falls back to the plain text anime title.
    property bool clearLogos: true
}
