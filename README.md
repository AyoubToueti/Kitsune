# Kitsune

A desktop anime streaming app. Kitsune browses and searches anime metadata
(powered by [AniList](https://anilist.co), with [Jikan](https://jikan.moe) for
episode lists), finds matching releases on [Nyaa](https://nyaa.si), and streams
them directly from torrents — without leaving the app.

Built with [Qt 6](https://www.qt.io/) + QML through
[CXX-Qt](https://kdab.github.io/cxx-qt/), with an embedded
[libmpv](https://mpv.io) video surface. The application logic is pure Rust in
`crates/kitsune-core`; the frontend is a thin QML layer on top of it.

## Install

Download the latest installer from the
[Releases page](https://github.com/AyoubToueti/Kitsune/releases/latest).

### Linux

Every release ships a portable AppImage, a Debian/Ubuntu `.deb`, and a
Fedora/openSUSE `.rpm`.

    # AppImage — runs on any distro
    chmod +x Kitsune-*-x86_64.AppImage
    ./Kitsune-*-x86_64.AppImage

    # Debian / Ubuntu
    sudo apt install ./kitsune_*_amd64.deb

    # Fedora / openSUSE
    sudo dnf install ./kitsune-*.x86_64.rpm

> The AppImage needs FUSE 2 to run. On newer distros where `libfuse2` is not
> installed, either install it (`libfuse2t64` on Ubuntu 24.04+) or run the
> AppImage with `--appimage-extract-and-run`.

Playback runs through an embedded libmpv, bundled with the AppImage, `.deb`,
and `.rpm` builds.

### Windows

Run the `Kitsune_*_x64-setup.exe` from the Releases page. libmpv and the Qt
runtime are bundled, so no separate install is needed.

## Features

- **Discovery** — trending rails, curated shelves, top charts, and a genre grid.
- **Browse & filter** — search with filters for genre, season, year, format,
  status, and streaming resolution.
- **Detail pages** — synopsis, metadata, related/recommended titles, trailer
  cards, and external streaming links.
- **Torrent streaming** — searches [Nyaa](https://nyaa.si) for releases, then
  ranks them with a pipeline ported from
  [Sonarr](https://github.com/Sonarr/Sonarr) before playing them through
  [librqbit](https://github.com/ikatson/rqbit) with stream-health monitoring.
- **RAM streaming** — plays through a bounded in-memory buffer by default;
  disk mode remains available and falls back automatically when space is low.
- **Downloads** — keep episodes locally and manage the queue per file: pause,
  resume, raise or lower a file's priority, or remove it. Packs that do not fit
  the target disk are blocked up front instead of failing mid-download, and a
  summary bar tracks speed and free space.
- **Local library** — continue-watching, watch progress, resume, and a
  per-title list status (watching / completed / planned / …).
- **Player** — embedded libmpv playback with a configurable timecode HUD
  (short, long, or time remaining), a wall clock, and wheel seeking over the
  controls.
- **External player** — hand a stream off to a local player such as
  [mpv](https://mpv.io).
- **Casting** — send the current episode to a DLNA/UPnP renderer or a
  Chromecast/Google Cast device on the same network. Includes direct URL entry,
  a fixed port range for durable firewall rules, and in-app firewall
  diagnostics. Chromecast streams are remuxed to fragmented MP4 with ffmpeg,
  with audio-track and embedded/external subtitle selection in the Cast menu.
- **AniList sign-in** — OAuth via a `kitsune://` deep link, with the token
  persisted across restarts.

## Screenshots

Drop PNGs into `docs/screenshots/` using the filenames below and they will
render. Suggested width: 1280px (the default window size).

| Home | Browse & filter |
| :--: | :-------------: |
| ![Home](docs/screenshots/home.png) | ![Browse](docs/screenshots/browse.png) |

| Detail page | Release Selector |
| :---------: | :---: |
| ![Detail page](docs/screenshots/detail.png) | ![Watch](docs/screenshots/watch.png) |

| List page | Settings |
| :-------: | :------: |
| ![List page](docs/screenshots/list.png) | ![Settings](docs/screenshots/settings.png) |

## Project structure

    crates/
      kitsune-core/      the whole application, with no UI dependency
        providers/       AniList + Jikan + Kitsu metadata providers
        indexer/         torrent search: Nyaa transport + Sonarr-derived ranking
        torrent/         librqbit session management + the stream HTTP bridge
        player/          player state, watch position, last-played release
        downloads/       download records and on-disk layout
        list/            the reader's AniList list, with a local cache
        auth/            AniList token store + OAuth flow
        settings/        persisted settings store
        diagnostics/     logging, crash capture, process metrics, speed test
        tests/           `cargo test` integration tests (wiremock, librqbit)
      kitsune-qt/        Qt6/QML frontend (CXX-Qt + embedded libmpv)
        src/             the CXX-Qt bridge: every QML-visible command
        cpp/             C++ QML items: the mpv video surface, net cache, helpers
        qml/             pages, controls, dialogs, singletons
        packaging/       AppImage/deb/rpm and NSIS installer definitions
    docs/                player debugging notes
    scripts/             version propagation

## Getting started

### With Nix (recommended on NixOS)

The `flake.nix` dev shell provides the Rust toolchain, Qt 6 and libmpv, and
builds the merged Qt prefix that CXX-Qt needs on NixOS.

    nix develop

### Without Nix

Install Rust, a Qt 6.8+ development kit (with the Qt SVG module), CMake, Ninja,
`pkg-config` and the libmpv development files, then:

    cargo build -p kitsune-qt

Windows needs a slightly different libmpv setup, because the published mpv
builds ship a MinGW import library that MSVC cannot link. See
`crates/kitsune-qt/README.md` for the full recipe.

### Run in development

    cargo run -p kitsune-qt

The QML is compiled into the binary by `build.rs`, so there is no separate
frontend dev server.

### Build

    cargo build -p kitsune-qt --release

## Testing

    cargo test -p kitsune-core -p kitsune-qt

`smoke_stream` is `#[ignore]`d because it needs real content and network access:

    cargo test -p kitsune-core --test smoke_stream -- --ignored --nocapture

The DLNA end-to-end test needs `gmrender-resurrect` 0.3.1+ (for
`--gstout-audiopipe`), `ffmpeg`, and the GStreamer plugins. CI builds the
renderer from source on every change. The Chromecast bridge test only needs
`ffmpeg` and exercises remuxing, selected audio mapping, external WebVTT
conversion and seek URLs without a real Cast device:

    cargo test -p kitsune-core --test cast_e2e --test dlna_stream --test chromecast_stream -- --ignored --nocapture

## Casting to a DLNA renderer or Chromecast

Open an episode, then use the cast button in the player controls. Kitsune
searches the LAN for DLNA MediaRenderers and Chromecast devices over mDNS
(`_googlecast._tcp.local.`), and also accepts a direct description URL (for
example `http://192.168.1.20:49152/description.xml`) or a Chromecast address
(for example `chromecast://192.168.1.20:8009`). Devices appear in the Cast
menu as soon as they respond while the scan keeps running in the background;
choosing a device stops the scan at that point. Playback starts on the TV at
the local player's current timestamp. The local
video is unloaded while casting and the player area becomes a focused
remote-control overlay. The regular player bar is hidden; the overlay itself
shows play/pause, 10-second seek buttons, a draggable timeline with
elapsed/total time, and **Stop Casting**. Stopping a cast hands the TV's
current timestamp back to libmpv, which resumes on this device. If the
renderer resets its clock while stopping, Kitsune falls back to the last
position it polled or seeked to instead of restarting at 00:00. If playback
ends on the TV on its own (the renderer stops or unloads the media, the
Chromecast app closes, or the media session goes idle), Kitsune detects it
within a couple of status polls, clears the casting overlay, and returns to
the local player at the last known position. Stop Casting always clears the
local cast even when the TV has already gone away or cannot be reached.

Some DLNA renderers delegate video to another app. BubbleUPnP's Local Renderer,
for example, uses its configured external video player: VLC accepts remote
pause/seek, while MX Player does not reliably accept remote pause. When
seeking while paused, Kitsune briefly resumes the renderer, seeks, then pauses
again because some renderers stop playback if `Seek` arrives while paused.

Chromecast requires `ffmpeg`/`ffprobe` on the Kitsune machine. MP4 files with
H.264 video and AAC audio (or no audio) are served directly; other containers
or codecs are remuxed to fragmented MP4 without re-encoding video. Unsupported
video codecs are reported instead of silently transcoding. A remuxed stream
starts from the local playback position, aligned to the nearest earlier video
keyframe; the receiver still cannot seek a chunked fragmented-MP4 response
once it is loaded, so seeking while casting is unavailable for remuxed streams.
The Cast menu lists embedded audio tracks with
language, codec and channel labels. Automatic uses the track marked default (or
the first one); choosing another track forces a remux so the TV receives that
stream. DLNA renderers keep their own default audio selection.

The Cast menu also lists embedded text subtitles and matching external `.srt`,
`.vtt`, `.ass`, `.ssa` or `.sub` sidecars, with Automatic and Off choices.
External sidecars are converted before the receiver loads the video; embedded
tracks are converted to WebVTT with ffmpeg on demand when the receiver requests
the subtitle URL, so video playback is not blocked while a cold torrent scans
the file. Bitmap subtitles are not supported, and some receivers do not render
subtitle tracks even though they accept them.

The cast bridge listens on the first free TCP port in **49200-49209** for both
protocols. Chromecast discovery uses mDNS on UDP 5353 (multicast), and Cast
control connects to the device on TCP 8009. Keeping
a small fixed range means one firewall rule keeps working across restarts; if
every port is busy, Kitsune falls back to a temporary port and shows the real
one in the Cast menu. The starting port is configurable under
**Settings → Casting**.

### Firewall troubleshooting

Kitsune does not change the firewall itself. If discovery finds no devices,
use **No devices? Help** beside Refresh in the player's Cast menu, or open
**Settings → Casting → Cast help**. Both open the same dialog: it shows the
configured LAN address, copyable firewall commands for your OS, optional SSDP
and mDNS rules when discovery itself is blocked, and a **Search for devices**
button
so the change can be tested immediately. After a cast starts, the Cast menu
also shows the live bridge address and a test URL when the renderer has not
requested the stream.

**Linux (ufw)**

    sudo ufw allow 49200:49209/tcp
    # or scope it to one interface:
    sudo ufw allow in on wlan0 to any port 49200 proto tcp

**Linux (firewalld)**

    sudo firewall-cmd --permanent --add-port=49200-49209/tcp
    sudo firewall-cmd --reload

**Linux (nftables / NixOS)**

    sudo nft add rule inet filter input tcp dport 49200-49209 accept

For NixOS, add to `configuration.nix` and rebuild:

    networking.firewall.allowedTCPPorts = [ 49200 49201 49202 49203 49204 49205 49206 49207 49208 49209 ];

**Windows** (PowerShell as Administrator)

    New-NetFirewallRule -DisplayName "Kitsune Casting" -Direction Inbound `
      -Protocol TCP -LocalPort 49200-49209 -Profile Private -Action Allow

**macOS**

    sudo /usr/libexec/ApplicationFirewall/socketfilterfw --add "/Applications/Kitsune.app"
    sudo /usr/libexec/ApplicationFirewall/socketfilterfw --unblockapp "/Applications/Kitsune.app"

If a device still cannot connect, check that both devices are on the same
Wi-Fi/LAN and that the network does not isolate clients (common on guest
networks and some mesh setups). The Cast menu's test URL can be opened from a
phone or another machine to confirm the bridge is reachable before blaming the
renderer. For Chromecast, also confirm that multicast DNS is not blocked and
that TCP 8009 is reachable on the TV.

## Releasing

The version lives in one place: `[workspace.package] version` in the root
`Cargo.toml`. Both crates inherit it, and Cargo regenerates `Cargo.lock` from it.

    # bump it (also updates the two Cargo.lock entries)
    node scripts/sync-version.mjs 1.3.0

Generate the changelog for the release (the range defaults to the last tag; pass
`HEAD` for the first release, which covers the full history):

    node scripts/changelog.mjs --version 1.3.0

Commit the bump and changelog, merge the PR, then tag the merge commit and push
the tag. The tag triggers `qt-release.yml`, which derives the installer version
from it and drafts the GitHub release with the AppImage, `.deb`, `.rpm` and
Windows installer attached:

    git tag -a v1.3.0 -m "v1.3.0"
    git push origin v1.3.0

The tag **must** match the version; `qt-release.yml` derives the installer
version from the tag name and fails if it does not.

The release workflow also publishes a `SHA256SUMS` manifest after both platform
builds finish. The in-app updater downloads the matching AppImage or Windows
installer, verifies it against that manifest, and only then offers to install
and restart. `.deb` and `.rpm` installs are package-manager owned, so the app
opens the release page instead of replacing them.

To exercise the update UI without cutting a release, serve a fake one:

    node scripts/mock-update.mjs

To verify that a download is no longer capped by the old 30-second deadline,
slow the mock stream so an 8 MiB asset takes about 38 seconds:

    node scripts/mock-update.mjs --bytes 8388608 --delay-ms 600

Windows CI also runs the real self-update path end to end on every run:
`ci.yml` installs the current build, serves a synthetic newer installer from
`scripts/mock-update.mjs`, and verifies the app closes, the NSIS installer
waits for it, replaces the binary, and relaunches the new version. See
`scripts/ci-windows-updater-e2e.ps1`.

Then run Kitsune with the printed `KITSUNE_UPDATE_API_BASE` and
`KITSUNE_UPDATE_INSTALL_KIND` values. The install-kind override also lets a
`cargo run` build pretend to be an AppImage or a package-managed install; see
the script header for the exact commands and the throttle-reset note. Clicking
**Review update**, or Settings → **Release notes**, opens the release-details
popup, and the mock release includes Markdown notes so the full flow can be
exercised.

## Credits

Kitsune stands on the work of others:

- **Metadata** — [AniList](https://anilist.co) (GraphQL API) and
  [Jikan](https://jikan.moe) (episode lists).
- **Torrent index** — [Nyaa](https://nyaa.si) (`nyaa.si`) for release search.
- **Release parsing & ranking** — the title/episode parser, normalizer, and
  release-ranking pipeline in `crates/kitsune-core/src/indexer/` are ported from the
  [Sonarr](https://github.com/Sonarr/Sonarr) project (specifically its
  `Parser`/`AnimeParser` and quality-resolution logic), adapted to the shapes
  anime indexers emit and re-implemented in Rust.
- **Torrent engine** — [librqbit](https://github.com/ikatson/rqbit).
- **Playback** — [libmpv](https://mpv.io) rendered into a Qt Quick
  framebuffer object.

## Recommended IDE setup

[VS Code](https://code.visualstudio.com/) + [rust-analyzer](https://marketplace.visualstudio.com/items?itemName=rust-lang.rust-analyzer)
+ the [Qt QML](https://marketplace.visualstudio.com/items?itemName=theqtcompany.qt-qml)
extension.

## License

MIT