{
  description = "Kitsune — Qt6/QML anime streaming app";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs { inherit system; };
    in {
      devShells.${system}.default = pkgs.mkShell {
        nativeBuildInputs = with pkgs; [
          # Rust toolchain
          rustc
          cargo
          rustfmt
          clippy
          rust-analyzer

          # Locates libmpv's include/link flags (build.rs probes it).
          pkg-config

          # Runs scripts/sync-version.mjs. No package manager and no frontend
          # toolchain: the QML is compiled into the binary by build.rs.
          nodejs_22

          # Qt6 build tooling. CMake + Ninja drive the cxx-qt build;
          # wrapQtAppsHook wires the runtime Qt plugin paths into any binary it
          # wraps (without it, a Qt app cannot find its platform plugin and
          # aborts with "could not find or load the Qt platform plugin").
          cmake
          ninja
          qt6.wrapQtAppsHook
        ];

        buildInputs = with pkgs; [
          # TLS for reqwest's default-tls feature (AniList, Jikan, Nyaa).
          openssl

          # The media player the app embeds. `mpv-unwrapped` ships the libmpv
          # shared library and the mpv/render.h header the video surface links
          # against; the plain `mpv` wrapper does not expose them.
          mpv
          mpv-unwrapped

          # ffmpeg/ffprobe sidecars for casting remux and transcode tiers.
          # Direct play works without them, but the dev shell should exercise
          # the full pipeline rather than fail at the first ffmpeg spawn.
          ffmpeg

          # Mesa from the same nixpkgs closure as Qt. Do NOT rely on the
          # system's `/run/opengl-driver`: its Mesa is built against a newer
          # glibc/X11 closure than the pinned Qt 6.11.2, and loading it here
          # makes Qt's Wayland EGL backend fail with "EGL not available"
          # (and its XCB GLX backend fail to find an FBConfig).
          mesa

          gmrender-resurrect

          # Qt6. `qtdeclarative` is QML/Quick; `qtbase` gives QtCore/Gui plus the
          # platform plugins; `qtsvg` supplies the SVG image-format PLUGIN, which
          # is what lets a QML `Image` decode an SVG at runtime (the linked
          # Qt6Svg library alone is not enough -- Qt loads the decoder as a
          # plugin from `plugins/imageformats`).
          #
          # No QtMultimedia: playback is embedded libmpv through the render API,
          # so Qt only provides the window and the QML scene graph.
          qt6.qtbase
          qt6.qtdeclarative
          qt6.qtsvg

          # Misc utilities
          git
          curl
        ];

        shellHook = ''
          # --- Qt6 merged prefix (REQUIRED for the CXX-Qt build) ---------------
          # CXX-Qt's Cargo-only build (qt-build-utils) asks `qmake -query
          # QT_INSTALL_LIBS` for a single lib directory and then looks for each
          # Qt module's .prl file there. On NixOS, Qt modules are split across
          # SEPARATE store paths (qtbase, qtdeclarative, ...), so the qtbase
          # qmake reports only qtbase/lib -- and libQt6Qml.prl (which lives in
          # qtdeclarative/lib) is never found, aborting with
          # "Could not find a prl path for Qt module: Qml".
          #
          # Fix: build ONE prefix that symlinks every Qt module's dirs together,
          # drop a qt.conf in it, and wrap qmake to always pass that qt.conf.
          # Then `qmake -query QT_INSTALL_LIBS` returns the merged lib dir, where
          # every module's .prl is present. Symlinks (not hardlinks) so the tree
          # stays removable.
          export QT6_MERGED_PREFIX="''${XDG_CACHE_HOME:-$HOME/.cache}/kitsune-qt6-merged"
          # Rebuild when the QML tree is missing, not just when the marker is
          # absent. Older versions of this script only linked a top-level
          # `qml` directory, but Nix Qt6 modules keep QML under
          # `lib/qt-6/qml`. That left an empty tree with a valid `.ready`, so
          # stale caches never repaired themselves.
          if [ ! -f "$QT6_MERGED_PREFIX/.ready" ] \
            || [ ! -e "$QT6_MERGED_PREFIX/qml/QtQuick/Controls/qmldir" ]; then
            rm -rf "$QT6_MERGED_PREFIX"
            # `libexec` matters: qmake -query QT_HOST_LIBEXECS points here and
            # that is where `moc` lives (not `bin`), so the merge must include it
            # or cxx-qt-build aborts with "Could not find moc".
            for sub in lib include plugins qml mkspecs bin libexec; do
              mkdir -p "$QT6_MERGED_PREFIX/$sub"
            done
            # QT_ADDITIONAL_PACKAGES_PREFIX_PATH lists every Qt module prefix
            # nixpkgs injected; symlink each module's dirs into one tree.
            for p in ''${QT_ADDITIONAL_PACKAGES_PREFIX_PATH//:/ }; do
              case "$p" in
                *qtbase*|*qtdeclarative*|*qtshadertools*|*qtsvg*|*qtlanguageserver*)
                  for sub in lib include mkspecs bin libexec; do
                    [ -d "$p/$sub" ] || continue
                    for f in "$p/$sub"/*; do
                      [ -e "$f" ] || continue
                      ln -sfn "$f" "$QT6_MERGED_PREFIX/$sub/$(basename "$f")"
                    done
                  done
                  # Qt6's actual QML module tree lives below lib/qt-6/qml.
                  # Merge it so qt.conf's Qml2Imports points at a complete
                  # 6.11.2 tree instead of an empty directory.
                  if [ -d "$p/lib/qt-6/qml" ]; then
                    for f in "$p/lib/qt-6/qml"/*; do
                      [ -e "$f" ] || continue
                      ln -sfn "$f" "$QT6_MERGED_PREFIX/qml/$(basename "$f")"
                    done
                  fi
                  ;;
              esac
            done
            cat > "$QT6_MERGED_PREFIX/qt.conf" <<QTCONF
[Paths]
Prefix = $QT6_MERGED_PREFIX
Libraries = $QT6_MERGED_PREFIX/lib
Headers = $QT6_MERGED_PREFIX/include
Plugins = $QT6_MERGED_PREFIX/plugins
Qml2Imports = $QT6_MERGED_PREFIX/qml
QTCONF
            touch "$QT6_MERGED_PREFIX/.ready"
          fi
          # A qmake that always injects the merged qt.conf.
          cat > "$QT6_MERGED_PREFIX/qmake" <<QMAKEWRAP
#!/bin/sh
exec "${pkgs.qt6.qtbase}/bin/qmake" -qtconf "$QT6_MERGED_PREFIX/qt.conf" "\$@"
QMAKEWRAP
          chmod +x "$QT6_MERGED_PREFIX/qmake"
          # Prepend so `qmake` on PATH is the wrapper, and pin QMAKE explicitly
          # since qt-build-utils reads the env var first.
          export QMAKE="$QT6_MERGED_PREFIX/qmake"
          export PATH="$QT6_MERGED_PREFIX:$PATH"

          # Qt searches QML_IMPORT_PATH first, then QML2_IMPORT_PATH, then the
          # Nix-specific NIXPKGS_QT6_QML_IMPORT_PATH. A shell or system profile
          # that injects modules from another Qt build can therefore select a
          # QtQuick.Controls plugin newer than the 6.11.2 libraries this app
          # links against, producing "uses incompatible Qt library". Put the
          # matching merged tree first in all three.
          export QML_IMPORT_PATH="$QT6_MERGED_PREFIX/qml''${QML_IMPORT_PATH:+:$QML_IMPORT_PATH}"
          export QML2_IMPORT_PATH="$QT6_MERGED_PREFIX/qml''${QML2_IMPORT_PATH:+:$QML2_IMPORT_PATH}"
          export NIXPKGS_QT6_QML_IMPORT_PATH="$QT6_MERGED_PREFIX/qml''${NIXPKGS_QT6_QML_IMPORT_PATH:+:$NIXPKGS_QT6_QML_IMPORT_PATH}"

          # Let Qt find its IMAGE-FORMAT plugins. On NixOS each Qt module keeps
          # its plugins under `<prefix>/lib/qt-6/plugins`, not the prefix root,
          # so the merged tree is not a complete plugin directory. Point
          # QT_PLUGIN_PATH straight at the module's plugin dir.
          export QT_PLUGIN_PATH="${pkgs.qt6.qtsvg}/lib/qt-6/plugins''${QT_PLUGIN_PATH:+:$QT_PLUGIN_PATH}"

          # Use the Mesa from this flake, not the host's /run/opengl-driver.
          # On this machine the system Mesa is built against a newer glibc and
          # X11/xcb closure than the pinned Qt 6.11.2. Loading it into this
          # shell makes Qt's Wayland EGL backend report "EGL not available" and
          # its XCB GLX backend fail with "Could not initialize GLX" -> abort.
          # The matching Mesa below links the same libglvnd, libwayland and
          # libX11 as Qt, so context creation works again.
          export __EGL_VENDOR_LIBRARY_FILENAMES="${pkgs.mesa}/share/glvnd/egl_vendor.d/50_mesa.json''${__EGL_VENDOR_LIBRARY_FILENAMES:+:$__EGL_VENDOR_LIBRARY_FILENAMES}"
          export LIBGL_DRIVERS_PATH="${pkgs.mesa}/lib/dri''${LIBGL_DRIVERS_PATH:+:$LIBGL_DRIVERS_PATH}"
          export __GLX_VENDOR_LIBRARY_NAME="''${__GLX_VENDOR_LIBRARY_NAME:-mesa}"
          # The GLX vendor is dlopen'd by name. Put the matching Mesa and
          # libglvnd first so XCB (e.g. when Wayland is unavailable) also
          # selects Mesa 26.2.2 rather than the host's /run/opengl-driver copy.
          export LD_LIBRARY_PATH="${pkgs.mesa}/lib:${pkgs.libglvnd}/lib''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

          # A compositor restart can leave stale WAYLAND_DISPLAY/XAUTHORITY
          # values in an already-open terminal. Qt then silently falls back to
          # X11 (or fails to connect), which looks exactly like the graphics
          # crash. Repair the common case by pointing at the live runtime files
          # when the inherited ones no longer exist.
          runtime_dir="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
          if [ -n "''${WAYLAND_DISPLAY:-}" ] && [ ! -S "$runtime_dir/$WAYLAND_DISPLAY" ]; then
            for socket in "$runtime_dir"/wayland-*; do
              [ -S "$socket" ] || continue
              export WAYLAND_DISPLAY="$(basename "$socket")"
              break
            done
          fi
          if [ -n "''${XAUTHORITY:-}" ] && [ ! -e "$XAUTHORITY" ]; then
            for auth in "$runtime_dir"/xauth_*; do
              [ -e "$auth" ] || continue
              export XAUTHORITY="$auth"
              break
            done
          fi

          echo "Kitsune dev shell"
          echo "  rustc : $(rustc --version)"
          echo "  cargo : $(cargo --version)"
          echo "  mpv   : $(mpv --version | head -1)"
        '';
      };
    };
}