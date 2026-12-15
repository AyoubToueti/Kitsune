//! Torrent engine and the local HTTP bridge used to stream to a player.

mod cast_server;
pub mod engine;
pub mod ffmpeg;
pub mod http_bridge;
pub mod lan;
pub mod magnet;
pub mod ram_storage;

pub use engine::{
    available_space, disk_can_fit, download_options, ensure_download_dir, fits_on_disk,
    playback_options, EngineConfig, TorrentEngine, TorrentProgress,
};
pub use ffmpeg::{
    chromecast_mode, find_external_subtitle, parse_probe_json, probe_url, ChromecastMode,
    MediaProbe,
};
pub use http_bridge::{
    api_for, bind_addr, cast_port_candidates, chromecast_stream_url_for,
    chromecast_subtitle_url_for, lan_bind_addr, lan_stream_url, mime_type_for_filename, stream_url,
    stream_url_for, with_start_param, BridgeStats, HttpBridge, CAST_PORT_RANGE, DEFAULT_CAST_PORT,
    DEFAULT_STREAM_PORT,
};
pub use lan::{is_usable_lan_ipv4, local_lan_interface, local_lan_ipv4, select_lan_ipv4};
pub use magnet::{build_magnet, parse_info_hash, MagnetError};
pub use ram_storage::{
    RamBufferConfig, RamPool, RamPoolStats, RamStorageFactory, DEFAULT_BUFFER_BYTES,
};
