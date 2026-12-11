#!/bin/sh
# Launcher installed to /usr/bin/kitsune by the .deb/.rpm.
#
# The real binary lives in /usr/lib/kitsune/bin so that its RUNPATH
# ($ORIGIN/../lib) resolves to the bundled Qt in /usr/lib/kitsune/lib. The Qt
# plugins and QML modules sit beside those under /usr/lib/kitsune, because
# dumping a whole Qt tree into /usr/bin is not acceptable. Qt only searches the
# compiled-in prefix for them, so the two paths are exported here.
set -e

PREFIX=/usr/lib/kitsune

QT_PLUGIN_PATH="$PREFIX/plugins${QT_PLUGIN_PATH:+:$QT_PLUGIN_PATH}"
QML2_IMPORT_PATH="$PREFIX/qml${QML2_IMPORT_PATH:+:$QML2_IMPORT_PATH}"
export QT_PLUGIN_PATH QML2_IMPORT_PATH

exec "$PREFIX/bin/kitsune" "$@"