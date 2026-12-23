//! Kitsune's Qt6/QML entry point.
//!
//! Loads `qml/main.qml` (embedded by `build.rs` under the
//! `qrc:/qt/qml/com/kitsune/app/` prefix) into a `QQmlApplicationEngine`.

// Launch as a GUI application on Windows, not a console one.
//
// Without this, Rust links the binary with the CONSOLE subsystem and Windows
// allocates a console window on every launch -- double-clicking the exe from
// Explorer, or starting it from a Start Menu shortcut, flashes a black terminal
// before (and behind) the app window. The Tauri build got a GUI subsystem from
// `tauri-build`; that crate is gone, and this attribute is the replacement.
//
// Scoped to non-debug builds on purpose: `cargo run` on Windows keeps its
// console, which is where the `eprintln!` diagnostics go while developing.
//
// Consequence in release: stdout/stderr handles are invalid, so `eprintln!` and
// `fprintf(stderr, ...)` become silent no-ops. That is acceptable -- logging
// already writes a rotating file under the OS data directory -- but it means a
// startup failure is only visible in that log, never in a console.
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod backend;
mod mpv;
mod netcache;
mod platcompat;
mod screenshot;
mod single_instance;
mod updater;

use cxx_qt_lib::{QGuiApplication, QQmlApplicationEngine, QUrl};

fn main() {
    // Do not let Qt register with the XDG desktop portal.
    //
    // Setting a desktop file name (below, for the Wayland taskbar icon) makes
    // Qt try to register the app with `org.freedesktop.host.portal.Registry`.
    // That lookup fails here with "App info not found for 'com.kitsune.app'",
    // because the entry it finds has an `Exec=` pointing at a build artifact
    // rather than this binary -- and the failure is only a noisy warning. This
    // switch turns the portal integration off entirely, so the message cannot
    // appear. It costs nothing: the app uses no portal features (no file
    // chooser, screenshot, or notification portal), and the taskbar icon is
    // supplied directly via `setWindowIcon`.
    //
    // MUST be set before `QGuiApplication` is constructed -- Qt reads it while
    // building the application object -- so it goes first, ahead of everything.
    std::env::set_var("QT_NO_XDG_DESKTOP_PORTAL", "1");

    // Force Qt's scene graph to OpenGL BEFORE the app is built.
    //
    // The embedded mpv surface is a `QQuickFramebufferObject` that renders
    // through libmpv's *OpenGL* render API. Qt 6 may otherwise pick the Vulkan
    // RHI (it does by default on some Wayland sessions), and a
    // QQuickFramebufferObject simply does not render there -- the video stays
    // black while mpv's audio, which runs on its own thread, keeps playing.
    // Pinning OpenGL removes that intermittent black-video-with-sound.
    force_opengl_rhi();

    // Install the process-wide `tracing` sink BEFORE anything logs.
    //
    // This was missing: `kitsune-qt` emitted `tracing::warn!`/`debug!` from
    // the torrent and player paths, but no subscriber was ever installed, so
    // every one of those lines was silently discarded. That is why a stuck
    // player produced no diagnostics at all.
    //
    // It writes to stdout (for `cargo run`) and to a rotating file under the
    // OS data directory, exactly like the Tauri build, so the log survives a
    // closed terminal and can be attached to a bug report.
    //
    // Verbosity knobs, both opt-in so a normal run stays quiet:
    //   RUST_LOG=debug            -- our own code, including the 1 Hz player
    //                                sampler
    //   KITSUNE_MPV_LOG=1         -- mpv's own log messages + player events
    //
    // The guard MUST live for the whole of `main`: dropping it stops the
    // logging thread and truncates buffered lines.
    let _log_guard = kitsune_core::diagnostics::logging::init_logging();
    eprintln!(
        "kitsune: logging to {}",
        kitsune_core::diagnostics::logging::log_file_path().display()
    );

    // CI-only hook for the Windows updater end-to-end test. Each launch
    // appends `<pid> <version>` to the report file. The very first launch
    // keeps KITSUNE_UPDATE_E2E_AUTO so it updates itself; the relaunched
    // instance clears it, so it only reports its new version and stays open.
    // Unset in every normal launch.
    if let Some(report_path) = std::env::var_os("KITSUNE_UPDATE_E2E_REPORT") {
        let report_path = std::path::PathBuf::from(report_path);
        let first_launch = !report_path.exists();
        if let Some(parent) = report_path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        if let Ok(mut report) = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&report_path)
        {
            use std::io::Write;
            let _ = writeln!(
                report,
                "{} {}",
                std::process::id(),
                kitsune_core::update::current_version()
            );
        }
        if !first_launch {
            std::env::remove_var("KITSUNE_UPDATE_E2E_AUTO");
        }
    }

    // Deep-link handling, before any Qt object exists.
    //
    // `kitsune://auth#access_token=...` is what AniList redirects to after the
    // reader authorises. The OS launches this executable to deliver it, so two
    // things have to happen here and nowhere later:
    //
    //   1. If an instance is ALREADY RUNNING, hand it the URL and exit. Doing
    //      this before `QGuiApplication` is what stops a second window from
    //      ever appearing -- the blank white one the reader used to get.
    //   2. Otherwise record the token NOW, before the QML engine loads. Then
    //      `Backend::new` restores it from disk and the app starts signed in,
    //      with no restart and no race against the UI.
    let pending_url = single_instance::auth_url_from_args(std::env::args());

    // Runtime for the bus only. The Backend builds its own later; this one
    // lives for the whole process. A multi-thread runtime is required
    // because zbus's connection dispatch task must keep running after the
    // initial `acquire()` returns -- otherwise a forwarded `ApplyAuthUrl`
    // from a second launch would never be answered.
    let bus_runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .expect("failed to build the bus runtime");

    if let Some(url) = pending_url.clone() {
        // A running instance is the one that should apply this.
        if bus_runtime.block_on(single_instance::forward(&url)) {
            eprintln!("kitsune: forwarded a sign-in to the running instance");
            return;
        }

        // No instance took it, so this process IS the one to apply it.
        match kitsune_core::auth::flow::parse_token(&url) {
            Some(token) => {
                let store = kitsune_core::auth::TokenStore::new();
                match store.write(&token) {
                    Ok(()) => eprintln!("kitsune: stored the AniList token from a deep link"),
                    Err(err) => eprintln!("kitsune: could not store the token: {err:#}"),
                }
            }
            // Not our URL, or no usable token. Deep links arrive from
            // anywhere, so this is not an error worth stopping for.
            None => eprintln!("kitsune: ignored a deep link with no token"),
        }
    }

    let mut app = QGuiApplication::new();
    let mut engine = QQmlApplicationEngine::new();

    // Tell the desktop environment which entry this window belongs to. On
    // Wayland the window's app_id comes from this, and the compositor matches
    // it against an installed `.desktop` file to choose the taskbar icon.
    // Without it the executable name ("kitsune") is used, which matches no
    // entry and shows a generic icon. The packaging ships
    // `com.kitsune.app.desktop` plus hicolor icons, so reuse that identity.
    screenshot::set_desktop_file_name("com.kitsune.app");

    // Give the window a real icon. On Wayland Qt otherwise sends
    // `xdg_toplevel_icon.set_icon(nil)`, which tells the compositor "no icon"
    // and overrides the app_id -> `.desktop` match above, so the taskbar falls
    // back to the generic placeholder. The asset is embedded by build.rs.
    screenshot::set_window_icon(":/qt/qml/com/kitsune/app/assets/logo.png");

    // Reset LC_NUMERIC to "C" AFTER constructing the app: Qt's QGuiApplication
    // constructor sets the locale from the environment, which overrides an
    // earlier setlocale. libmpv parses numbers with strtod and requires a dot
    // decimal separator, so a non-C locale makes it abort with
    // "Non-C locale detected".
    libc_setlocale();

    // Drop known-harmless Qt startup warnings before anything can emit them.
    screenshot::install_log_filter();

    // Register the embedded mpv QML item before any QML loads.
    mpv::register();

    // Dev aid: KITSUNE_OPEN_ID=<id> makes the app push the detail page for that
    // AniList id on startup, so a screenshot can capture it without a click.
    let open_id: i32 = std::env::var("KITSUNE_OPEN_ID")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(0);
    // KITSUNE_OPEN_BROWSE=1 pushes the browse page on startup, for screenshots.
    let open_browse: bool = std::env::var("KITSUNE_OPEN_BROWSE").is_ok();
    // KITSUNE_OPEN_SCHEDULE=1 pushes the schedule page on startup.
    let open_schedule: bool = std::env::var("KITSUNE_OPEN_SCHEDULE").is_ok();
    // KITSUNE_OPEN_TOP=1 pushes the top-rated page on startup.
    let open_top: bool = std::env::var("KITSUNE_OPEN_TOP").is_ok();
    // KITSUNE_OPEN_MYLIST=1 pushes the reader's list page on startup.
    let open_mylist: bool = std::env::var("KITSUNE_OPEN_MYLIST").is_ok();
    // KITSUNE_OPEN_SETTINGS=1 pushes the settings page on startup.
    let open_settings: bool = std::env::var("KITSUNE_OPEN_SETTINGS").is_ok();
    // KITSUNE_OPEN_WATCH=<url> pushes the watch page and plays the URL.
    let watch_url: String = std::env::var("KITSUNE_OPEN_WATCH").unwrap_or_default();
    // KITSUNE_OPEN_EPISODE="<animeId>:<episode>" opens the watch modal for that
    // episode, for screenshots and the smoke test. `absoluteEpisode` defaults
    // to `episode`.
    let (open_episode_anime, open_episode_number): (i32, i32) =
        std::env::var("KITSUNE_OPEN_EPISODE")
            .ok()
            .and_then(|v| {
                let (a, e) = v.split_once(':')?;
                Some((a.parse().ok()?, e.parse().ok()?))
            })
            .unwrap_or((0, 0));
    // KITSUNE_AUTOPLAY=1 makes the watch modal pick the first release and its
    // first file on its own, so the buffering/player stage can be screenshotted
    // without a click. Development only.
    let auto_play: bool = std::env::var("KITSUNE_AUTOPLAY").is_ok();

    // `initialProperties` seeds the root object's properties before the QML
    // runs, so `initialOpenId` is already set when Component.onCompleted fires.
    // Each cxx-qt-lib method consumes the `Pin`, so a fresh `as_mut()` is taken
    // for each call.
    {
        let mut props = cxx_qt_lib::QMap::<cxx_qt_lib::QMapPair_QString_QVariant>::default();
        props.insert(
            cxx_qt_lib::QString::from("initialOpenId"),
            cxx_qt_lib::QVariant::from(&open_id),
        );
        props.insert(
            cxx_qt_lib::QString::from("initialBrowse"),
            cxx_qt_lib::QVariant::from(&open_browse),
        );
        props.insert(
            cxx_qt_lib::QString::from("initialSchedule"),
            cxx_qt_lib::QVariant::from(&open_schedule),
        );
        props.insert(
            cxx_qt_lib::QString::from("initialTop"),
            cxx_qt_lib::QVariant::from(&open_top),
        );
        props.insert(
            cxx_qt_lib::QString::from("initialMyList"),
            cxx_qt_lib::QVariant::from(&open_mylist),
        );
        props.insert(
            cxx_qt_lib::QString::from("initialSettings"),
            cxx_qt_lib::QVariant::from(&open_settings),
        );
        let watch_qstring = cxx_qt_lib::QString::from(&watch_url);
        props.insert(
            cxx_qt_lib::QString::from("initialWatchUrl"),
            cxx_qt_lib::QVariant::from(&watch_qstring),
        );
        props.insert(
            cxx_qt_lib::QString::from("initialEpisodeAnime"),
            cxx_qt_lib::QVariant::from(&open_episode_anime),
        );
        props.insert(
            cxx_qt_lib::QString::from("initialEpisodeNumber"),
            cxx_qt_lib::QVariant::from(&open_episode_number),
        );
        props.insert(
            cxx_qt_lib::QString::from("autoPlay"),
            cxx_qt_lib::QVariant::from(&auto_play),
        );
        if let Some(engine) = engine.as_mut() {
            engine.set_initial_properties(&props);
        }
    }

    // Claim the bus name so a later launch knows to forward here instead of
    // opening a window. The guard MUST outlive `app.exec()`: dropping it
    // releases the name, and the next launch would then think IT is the first
    // instance.
    let _bus_guard = match bus_runtime.block_on(single_instance::acquire()) {
        Ok(guard) => guard,
        Err(err) => {
            // No session bus (a bare TTY, a broken environment). The app still
            // runs as a single window; only deep-link forwarding is lost, and
            // refusing to start over that would be a poor trade.
            eprintln!("kitsune: single-instance unavailable: {err}");
            None
        }
    };

    // Attach the HTTP disk cache BEFORE load(). The engine only consults the
    // factory when it builds its network manager, which happens on the first
    // network request -- so installing it later would miss the first images
    // and, worse, do nothing at all if a manager already existed.
    if let Some(engine) = engine.as_mut() {
        netcache::install(engine);
    }

    if let Some(engine) = engine.as_mut() {
        // On failure Qt logs "QQmlApplicationEngine failed to load component"
        // to stderr, which is the signal the smoke run greps for.
        engine.load(&QUrl::from("qrc:/qt/qml/com/kitsune/app/qml/main.qml"));
        eprintln!("kitsune: load() returned");
    }

    // Dev/CI aid: with KITSUNE_SCREENSHOT=<path> set, grab the window after the
    // scene settles and quit. External capture tools are unreliable here (see
    // repo memory), so the app photographs itself.
    if let Ok(path) = std::env::var("KITSUNE_SCREENSHOT") {
        let delay = std::env::var("KITSUNE_SCREENSHOT_DELAY_MS")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(2500);
        screenshot::save_after(&path, delay);
    }

    if let Some(app) = app.as_mut() {
        app.exec();
    }
}

/// Force the Qt Quick scene graph onto the OpenGL RHI, which the mpv
/// `QQuickFramebufferObject` requires. Honours an explicit user override so a
/// developer can still experiment with another backend.
fn force_opengl_rhi() {
    // Only set it when the caller has not chosen a backend themselves.
    if std::env::var_os("QSG_RHI_BACKEND").is_none() {
        // `qputenv` on the C++ side: the portable spelling of what used to be
        // a raw `setenv`, which does not exist in the MSVC CRT.
        platcompat::set_env("QSG_RHI_BACKEND", "opengl");
    }
}

/// Reset the numeric locale to "C" for C libraries (libmpv) that parse numbers
/// with `strtod` and assume a dot decimal separator.
fn libc_setlocale() {
    // Delegated to C++ so the `LC_NUMERIC` constant comes from the CRT in use.
    // The old hand-written `extern "C"` hardcoded glibc's value (1), which is
    // 2 on MSVC -- so on Windows it silently reset the wrong category.
    platcompat::reset_numeric_locale();
}
