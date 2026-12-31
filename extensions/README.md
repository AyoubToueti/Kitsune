# Kitsune extensions

An extension is a folder with two files:

    <data dir>/kitsune/extensions/<id>/manifest.json
    <data dir>/kitsune/extensions/<id>/extension.wasm

The data dir is `~/.local/share` on Linux and `%APPDATA%` on Windows. They are
loaded at startup. An extension with the id `nyaa` replaces the built-in Nyaa
source.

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
