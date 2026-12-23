#!/usr/bin/env node
// Serve a fake GitHub release so the update UI can be exercised locally.
//
// Usage:
//   node scripts/mock-update.mjs
//   node scripts/mock-update.mjs --version 9.9.9 --port 8765 --bytes 8388608
//   node scripts/mock-update.mjs --bytes 8388608 --delay-ms 600
//
// `--delay-ms` controls the gap between 128 KiB chunks. The default is 40ms;
// use 600ms to make an 8 MiB asset take longer than the old 30-second
// download deadline and verify that slow downloads now finish.
//
// Then run Kitsune against it:
//
//   KITSUNE_UPDATE_API_BASE=http://127.0.0.1:8765 \
//   KITSUNE_UPDATE_INSTALL_KIND=appimage \
//   cargo run -p kitsune-qt
//
// `KITSUNE_UPDATE_INSTALL_KIND` makes a normal `cargo run` build pretend to be
// an AppImage, so the Download button is present. Use `package` to see the
// ".deb/.rpm managed by your package manager" path instead.
//
// The startup check is throttled to once a day, so either use
// Settings → Updates → Check now, or delete the throttle file first:
//
//   rm -f "${XDG_DATA_HOME:-$HOME/.local/share}/kitsune/update.json"
//
// The fake installer is ordinary bytes, not a real executable: this script is
// for checking the banner, progress, confirmation, and error paths. Installing
// from it would fail (as it should).
//
// For the Windows CI updater end-to-end test, `--windows-installer <path>`
// serves a real built installer instead, with its real size and SHA-256, so
// the app downloads, verifies, and runs it exactly like a published release:
//
//   node scripts/mock-update.mjs --version 99.9.9 --instant \
//     --windows-installer Kitsune_99.9.9_x64-setup.exe

import { createServer } from "node:http";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";

const argv = process.argv.slice(2);
function arg(name, fallback) {
  const i = argv.indexOf(`--${name}`);
  return i >= 0 && argv[i + 1] ? argv[i + 1] : fallback;
}

const PORT = Number(arg("port", process.env.PORT || 8765));
const VERSION = arg("version", "9.9.9");
const TOTAL_BYTES = Number(arg("bytes", 8 * 1024 * 1024));
const DELAY_MS = Math.max(0, Number(arg("delay-ms", 40)));
const INSTANT = argv.includes("--instant");
const WINDOWS_INSTALLER = arg("windows-installer", "");
const HOST = "127.0.0.1";
const BASE = `http://${HOST}:${PORT}`;
const REPO = "AyoubToueti/Kitsune";

const assets = [
  {
    kind: "appimage",
    name: `Kitsune-${VERSION}-x86_64.AppImage`,
    bytes: Buffer.alloc(TOTAL_BYTES, 0x41),
  },
  {
    kind: "windows",
    name: `Kitsune_${VERSION}_x64-setup.exe`,
    bytes: WINDOWS_INSTALLER
      ? readFileSync(WINDOWS_INSTALLER)
      : Buffer.alloc(TOTAL_BYTES, 0x42),
    instant: Boolean(WINDOWS_INSTALLER),
  },
  {
    kind: "deb",
    name: `kitsune_${VERSION}_amd64.deb`,
    bytes: Buffer.alloc(TOTAL_BYTES, 0x43),
  },
  {
    kind: "rpm",
    name: `kitsune-${VERSION}-1.x86_64.rpm`,
    bytes: Buffer.alloc(TOTAL_BYTES, 0x44),
  },
].map((asset) => ({
  ...asset,
  url: `${BASE}/assets/${encodeURIComponent(asset.name)}`,
  sha256: createHash("sha256").update(asset.bytes).digest("hex"),
}));

const release = {
  tag_name: `v${VERSION}`,
  name: `Kitsune ${VERSION}`,
  html_url: `https://github.com/${REPO}/releases/tag/v${VERSION}`,
  body: `## What's new in Kitsune ${VERSION}

This release is **served locally by \`scripts/mock-update.mjs\`** so every update
surface can be exercised without publishing anything.

### Highlights

- The update banner now opens a scrollable release-details popup instead of
  jumping straight into Settings.
- The popup shows this Markdown body, the version transition, the publish date,
  and the matching asset size.
- Download progress, checksum verification, and the install confirmation all
  stay in one place.
- The Settings gear shows a red dot while an update is waiting.
- Package-managed installs (\`.deb\`/\`.rpm\`) still fall back to the release page
  instead of trying to replace themselves.

### Test checklist

1. Confirm the banner appears after the startup check.
2. Click **Later** and verify the gear dot remains visible.
3. Click **Review update** and confirm the banner disappears while this popup
   opens.
4. Scroll these notes and follow the repository link.
5. Download the mock AppImage, watch progress, then cancel at the restart
   confirmation.
6. Restart with \`KITSUNE_UPDATE_INSTALL_KIND=package\` and confirm the
   release-page path appears instead of a download button.

### Under the hood

- Release notes arrive in the same GitHub release response as the version and
  assets; the popup does not make a second network request.
- The mock server advertises AppImage, Windows, Debian, and RPM assets with a
  matching \`SHA256SUMS\` manifest.
- Downloads are streamed in chunks so the progress bar moves through several
  steps instead of jumping from 0 to 100.
- The fake installer bytes are deliberately not executable, so an attempted
  install is expected to fail cleanly after confirmation.

*These are test notes, not a real changelog.*

[Open the repository](https://github.com/${REPO}) · [View this release](https://github.com/${REPO}/releases/tag/v${VERSION})
`,
  published_at: new Date().toISOString(),
  prerelease: false,
  draft: false,
  assets: [
    ...assets.map((asset) => ({
      name: asset.name,
      browser_download_url: asset.url,
      size: asset.bytes.length,
      content_type: "application/octet-stream",
    })),
    {
      name: "SHA256SUMS",
      browser_download_url: `${BASE}/SHA256SUMS`,
      size: 0,
      content_type: "text/plain",
    },
  ],
};

const checksums = assets.map((asset) => `${asset.sha256}  ${asset.name}`).join("\n") + "\n";

function send(res, status, type, body) {
  res.writeHead(status, {
    "Content-Type": type,
    "Content-Length": Buffer.byteLength(body),
    "Cache-Control": "no-store",
  });
  res.end(body);
}

function streamAsset(res, asset) {
  res.writeHead(200, {
    "Content-Type": "application/octet-stream",
    "Content-Length": asset.bytes.length,
    "Cache-Control": "no-store",
  });

  if (INSTANT || asset.instant) {
    res.end(asset.bytes);
    return;
  }

  // 128 KiB per tick, so the progress bar moves through several steps
  // instead of jumping from 0 to 100 in one frame.
  const chunk = 128 * 1024;
  let offset = 0;
  const timer = setInterval(() => {
    const next = Math.min(offset + chunk, asset.bytes.length);
    res.write(asset.bytes.subarray(offset, next));
    offset = next;
    if (offset >= asset.bytes.length) {
      clearInterval(timer);
      res.end();
    }
  }, DELAY_MS);

  res.on("close", () => clearInterval(timer));
}

const server = createServer((req, res) => {
  const pathname = decodeURIComponent(new URL(req.url, BASE).pathname);

  if (pathname === `/repos/${REPO}/releases/latest`) {
    send(res, 200, "application/json", JSON.stringify(release));
    return;
  }

  if (pathname === "/SHA256SUMS") {
    send(res, 200, "text/plain", checksums);
    return;
  }

  if (pathname.startsWith("/assets/")) {
    const name = pathname.slice("/assets/".length);
    const asset = assets.find((candidate) => candidate.name === name);
    if (asset) {
      streamAsset(res, asset);
      return;
    }
  }

  send(res, 404, "text/plain", "not found\n");
});

server.listen(PORT, HOST, () => {
  console.log(`mock update server: ${BASE}`);
  console.log(`release: v${VERSION} (${(TOTAL_BYTES / 1024 / 1024).toFixed(1)} MiB synthetic assets)`);
  if (WINDOWS_INSTALLER) {
    console.log(`windows installer: real ${WINDOWS_INSTALLER}`);
  }
  console.log(`stream: 128 KiB every ${DELAY_MS}ms (${(TOTAL_BYTES / 1024 / 128 * DELAY_MS / 1000).toFixed(1)}s total)`);
  console.log("body: detailed Markdown notes for the release-details popup");
  console.log("");
  console.log("Run Kitsune against it:");
  console.log(`  KITSUNE_UPDATE_API_BASE=${BASE} \\`);
  console.log("  KITSUNE_UPDATE_INSTALL_KIND=appimage \\");
  console.log("  cargo run -p kitsune-qt");
  console.log("");
  console.log("Use KITSUNE_UPDATE_INSTALL_KIND=package to see the package-manager path.");
  console.log("Delete the throttle file to make the startup check run:");
  console.log('  rm -f "${XDG_DATA_HOME:-$HOME/.local/share}/kitsune/update.json"');
  console.log("");
  console.log("Press Ctrl+C to stop.");
});

process.on("SIGINT", () => {
  server.close(() => process.exit(0));
});
