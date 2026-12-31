# Kitsune extensions

An extension is a folder with two files:

    <data dir>/kitsune/extensions/<id>/manifest.json
    <data dir>/kitsune/extensions/<id>/extension.wasm

The data dir is `~/.local/share` on Linux and `%APPDATA%` on Windows. They are
loaded at startup. An extension with the id `nyaa` replaces the built-in Nyaa
source.

## Updates

At startup the app reads `index.json` from the repository's `extensions`
release and installs newer versions. To ship a fix, change the
extension, **raise `version` in its `manifest.json`**, and push to `main`;
`.github/workflows/extensions.yml` does the rest. Without a new version nothing
is published.

Anyone who can push to `main` or edit releases can therefore run extension code
on users' machines, inside the sandbox below.

Settings → Extensions lists, installs, disables and removes sources. At startup
only installed extensions are updated, plus `nyaa` unless it was removed.

Set `KITSUNE_EXTENSION_INDEX=off` while working on an extension locally, or the
published copy may replace yours if its version is higher.

## Build and install the Nyaa extension (Linux)

    rustup target add wasm32-unknown-unknown
    cd extensions/nyaa
    cargo build --release --target wasm32-unknown-unknown
    dest=~/.local/share/kitsune/extensions/nyaa
    mkdir -p "$dest"
    cp manifest.json "$dest/"
    cp target/wasm32-unknown-unknown/release/kitsune_ext_nyaa.wasm "$dest/extension.wasm"

## The contract

See `crates/kitsune-ext-api`. Network access is `kitsune_http_get` only: HTTPS
GET to the manifest's `allowed_hosts`, checked again on every redirect.
Extism's built-in HTTP is disabled.

## Sources

| id | Site | Notes |
| --- | --- | --- |
| `nyaa` | nyaa.si | RSS, English-translated anime |
| `nekobt` | nekobt.to | public JSON API, no key; up to 100 results |
| `subsplease` | subsplease.org | site's JSON search; no seeder counts |
