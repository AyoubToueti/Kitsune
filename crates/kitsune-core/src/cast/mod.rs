use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{bail, Context, Result};
use futures_util::StreamExt;
use rupnp::ssdp::{SearchTarget, URN};
use rupnp::{Device, Service};

use crate::torrent::with_start_param;

mod chromecast;
pub mod didl;
pub mod firewall;
pub mod time;

use chromecast::{
    ChromecastEndReason, ChromecastMedia, ChromecastState, ChromecastStatus, SharedChromecast,
};
pub use didl::{build_didl_metadata, build_set_av_transport_uri_args, xml_escape, MediaDetails};
pub use firewall::{
    cast_help_info, firewall_help, firewall_help_for, firewall_help_range, firewall_help_range_for,
    network_info, CastHelpInfo, CastNetworkInfo, FirewallHelp,
};
pub use time::{format_hms, parse_hms};

const AV_TRANSPORT: URN = URN::service("schemas-upnp-org", "AVTransport", 1);
const RENDERING_CONTROL: URN = URN::service("schemas-upnp-org", "RenderingControl", 1);
const MEDIA_RENDERER: URN = URN::device("schemas-upnp-org", "MediaRenderer", 1);
const ACTION_TIMEOUT: Duration = Duration::from_secs(4);
const SEEK_READY_TIMEOUT: Duration = Duration::from_secs(4);
const CAST_STATUS_TIMEOUT: Duration = Duration::from_secs(3);
const CAST_COMMAND_TIMEOUT: Duration = Duration::from_secs(5);
const CAST_STOP_LOCK_TIMEOUT: Duration = Duration::from_secs(4);
const CAST_SNAPSHOT_TIMEOUT: Duration = Duration::from_secs(5);

async fn cast_timeout<T>(
    duration: Duration,
    label: &str,
    future: impl std::future::Future<Output = Result<T>>,
) -> Result<T> {
    tokio::time::timeout(duration, future)
        .await
        .map_err(|_| anyhow::anyhow!("{label} timed out after {}s", duration.as_secs()))?
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum CastProtocol {
    #[default]
    Dlna,
    Chromecast,
}

/// Cancellation handle for an in-flight renderer discovery scan.
///
/// Clones share the same state, so the backend can keep one and call
/// [`CastDiscoveryCancel::cancel`] when the reader picks a device or starts a
/// new scan.
#[derive(Clone)]
pub struct CastDiscoveryCancel {
    cancelled: Arc<tokio::sync::watch::Sender<bool>>,
}

impl Default for CastDiscoveryCancel {
    fn default() -> Self {
        Self::new()
    }
}

impl CastDiscoveryCancel {
    pub fn new() -> Self {
        let (sender, _) = tokio::sync::watch::channel(false);
        Self {
            cancelled: Arc::new(sender),
        }
    }

    pub fn cancel(&self) {
        self.cancelled.send_replace(true);
    }

    pub fn is_cancelled(&self) -> bool {
        *self.cancelled.borrow()
    }

    async fn cancelled(&self) {
        let mut receiver = self.cancelled.subscribe();
        loop {
            if *receiver.borrow() {
                return;
            }
            if receiver.changed().await.is_err() {
                return;
            }
        }
    }
}

enum DiscoveryEvent {
    Device(CastDevice),
    Finished { error: Option<String> },
}

impl CastProtocol {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Dlna => "dlna",
            Self::Chromecast => "chromecast",
        }
    }
}

impl std::fmt::Display for CastProtocol {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(self.as_str())
    }
}

impl std::str::FromStr for CastProtocol {
    type Err = anyhow::Error;

    fn from_str(value: &str) -> Result<Self> {
        match value.to_ascii_lowercase().as_str() {
            "dlna" | "upnp" => Ok(Self::Dlna),
            "chromecast" | "cast" => Ok(Self::Chromecast),
            _ => bail!("unknown cast protocol {value:?}"),
        }
    }
}

#[derive(Debug, Clone)]
pub struct CastDevice {
    pub friendly_name: String,
    pub udn: String,
    pub location: String,
    pub device_type: String,
    pub protocol: CastProtocol,
    device: Option<Device>,
    service: Option<Service>,
    rendering_control: Option<Service>,
    chromecast_host: Option<String>,
    chromecast_port: Option<u16>,
}

impl CastDevice {
    pub fn chromecast_addr(&self) -> Option<(String, u16)> {
        self.chromecast_host.clone().zip(self.chromecast_port)
    }

    async fn action(&self, action: &str, payload: &str) -> Result<HashMap<String, String>> {
        let device = self
            .device
            .as_ref()
            .context("this cast device is not a DLNA renderer")?;
        let service = self
            .service
            .as_ref()
            .context("this DLNA renderer exposes no AVTransport service")?;
        let response = tokio::time::timeout(
            ACTION_TIMEOUT,
            service.action(device.url(), action, payload),
        )
        .await
        .with_context(|| {
            format!(
                "UPnP action {action} timed out after {}s on {}",
                ACTION_TIMEOUT.as_secs(),
                self.friendly_name
            )
        })?;
        response.with_context(|| format!("UPnP action {action} failed on {}", self.friendly_name))
    }

    async fn rendering_action(
        &self,
        action: &str,
        payload: &str,
    ) -> Result<HashMap<String, String>> {
        let device = self
            .device
            .as_ref()
            .context("this cast device is not a DLNA renderer")?;
        let service = self.rendering_control.as_ref().with_context(|| {
            format!("{} exposes no RenderingControl service", self.friendly_name)
        })?;
        let response = tokio::time::timeout(
            ACTION_TIMEOUT,
            service.action(device.url(), action, payload),
        )
        .await
        .with_context(|| {
            format!(
                "UPnP rendering action {action} timed out after {}s on {}",
                ACTION_TIMEOUT.as_secs(),
                self.friendly_name
            )
        })?;
        response.with_context(|| {
            format!(
                "UPnP rendering action {action} failed on {}",
                self.friendly_name
            )
        })
    }

    pub fn supports_volume(&self) -> bool {
        self.protocol == CastProtocol::Chromecast || self.rendering_control.is_some()
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PositionInfo {
    pub track: String,
    pub duration_secs: Option<u64>,
    pub position_secs: Option<u64>,
    pub rel_time: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TransportInfo {
    pub state: String,
    pub status: String,
    pub speed: String,
}

#[derive(Debug)]
enum CastTransport {
    Dlna,
    Chromecast(SharedChromecast),
}

#[derive(Debug)]
pub struct CastSession {
    device: CastDevice,
    transport: CastTransport,
    paused: AtomicBool,
    last_position_secs: AtomicU64,
    last_duration_secs: AtomicU64,
    io: Arc<tokio::sync::Mutex<()>>,
    start_warning: std::sync::Mutex<Option<String>>,
}

#[derive(Debug, Clone, Default)]
pub struct CastLoadOptions {
    pub start_position_secs: u64,
    pub subtitle_url: Option<String>,
    pub subtitle_name: Option<String>,
    pub subtitle_language: Option<String>,
    pub remux: bool,
}

/// Why the renderer stopped playing without the app asking it to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CastRemoteEnd {
    Stopped,
    Finished,
    Interrupted,
    AppClosed,
    Failed,
}

impl CastRemoteEnd {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Stopped => "stopped",
            Self::Finished => "finished",
            Self::Interrupted => "interrupted",
            Self::AppClosed => "app_closed",
            Self::Failed => "failed",
        }
    }
}

impl From<ChromecastEndReason> for CastRemoteEnd {
    fn from(reason: ChromecastEndReason) -> Self {
        match reason {
            ChromecastEndReason::AppClosed => Self::AppClosed,
            ChromecastEndReason::SessionGone => Self::Stopped,
            ChromecastEndReason::Idle(rust_cast::channels::media::IdleReason::Cancelled) => {
                Self::Stopped
            }
            ChromecastEndReason::Idle(rust_cast::channels::media::IdleReason::Finished) => {
                Self::Finished
            }
            ChromecastEndReason::Idle(rust_cast::channels::media::IdleReason::Interrupted) => {
                Self::Interrupted
            }
            ChromecastEndReason::Idle(rust_cast::channels::media::IdleReason::Error) => {
                Self::Failed
            }
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct CastSnapshot {
    pub position_secs: Option<u64>,
    pub duration_secs: Option<u64>,
    pub rel_time: String,
    pub state: String,
    pub status: String,
    pub speed: String,
    pub last_known_position_secs: u64,
    /// True when the renderer answered the status query. False means the
    /// device could not be reached or timed out.
    pub status_ok: bool,
    /// Set when the renderer reports that playback is no longer active.
    pub remote_ended: Option<CastRemoteEnd>,
}

impl CastSession {
    pub fn device(&self) -> &CastDevice {
        &self.device
    }

    pub fn is_paused(&self) -> bool {
        self.paused.load(Ordering::Relaxed)
    }

    pub fn last_known_position_secs(&self) -> u64 {
        self.last_position_secs.load(Ordering::Relaxed)
    }

    pub fn last_known_duration_secs(&self) -> u64 {
        self.last_duration_secs.load(Ordering::Relaxed)
    }

    pub fn take_start_warning(&self) -> Option<String> {
        self.start_warning
            .lock()
            .ok()
            .and_then(|mut warning| warning.take())
    }

    fn set_start_warning(&self, message: String) {
        if let Ok(mut warning) = self.start_warning.lock() {
            *warning = Some(message);
        }
    }

    fn remember_position(&self, position_secs: u64) {
        self.last_position_secs
            .store(position_secs, Ordering::Relaxed);
    }

    fn remember_duration(&self, duration_secs: u64) {
        if duration_secs > 0 {
            self.last_duration_secs
                .store(duration_secs, Ordering::Relaxed);
        }
    }

    async fn av_action_locked(
        &self,
        action: &str,
        payload: &str,
    ) -> Result<HashMap<String, String>> {
        self.device.action(action, payload).await
    }

    async fn play_locked(&self) -> Result<()> {
        match &self.transport {
            CastTransport::Dlna => {
                self.av_action_locked("Play", "<InstanceID>0</InstanceID><Speed>1</Speed>")
                    .await?;
            }
            CastTransport::Chromecast(state) => {
                cast_timeout(CAST_COMMAND_TIMEOUT, "Chromecast play", state.play()).await?
            }
        }
        self.paused.store(false, Ordering::Relaxed);
        Ok(())
    }

    async fn pause_locked(&self) -> Result<()> {
        match &self.transport {
            CastTransport::Dlna => {
                self.av_action_locked("Pause", "<InstanceID>0</InstanceID>")
                    .await?;
            }
            CastTransport::Chromecast(state) => {
                cast_timeout(CAST_COMMAND_TIMEOUT, "Chromecast pause", state.pause()).await?
            }
        }
        self.paused.store(true, Ordering::Relaxed);
        Ok(())
    }

    pub async fn play(&self) -> Result<()> {
        let _guard = self.io.lock().await;
        self.play_locked().await
    }

    pub async fn pause(&self) -> Result<()> {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(2);

        let last_error = loop {
            let result = {
                let _guard = self.io.lock().await;
                self.pause_locked().await
            };

            match result {
                Ok(()) => return Ok(()),
                Err(err) => {
                    if tokio::time::Instant::now() >= deadline {
                        break err;
                    }

                    // Renderers may advertise PLAYING a moment before Pause
                    // becomes legal. Retry only while the renderer still says
                    // it is playing.
                    match self.get_transport_info().await {
                        Ok(info) if info.state.contains("PLAYING") => {}
                        _ => break err,
                    }
                    tokio::time::sleep(Duration::from_millis(200)).await;
                }
            }
        };

        Err(last_error).context("renderer did not accept Pause")
    }

    pub async fn toggle_pause(&self) -> Result<bool> {
        if self.is_paused() {
            self.play().await?;
            Ok(false)
        } else {
            self.pause().await?;
            Ok(true)
        }
    }

    pub async fn stop(&self) -> Result<()> {
        let _guard = self.io.lock().await;
        self.stop_locked().await
    }

    async fn stop_locked(&self) -> Result<()> {
        match &self.transport {
            CastTransport::Dlna => {
                self.av_action_locked("Stop", "<InstanceID>0</InstanceID>")
                    .await?;
            }
            CastTransport::Chromecast(state) => {
                cast_timeout(CAST_COMMAND_TIMEOUT, "Chromecast stop", state.stop()).await?
            }
        }
        self.paused.store(false, Ordering::Relaxed);
        Ok(())
    }

    pub async fn seek(&self, position_secs: u64) -> Result<()> {
        let _guard = self.io.lock().await;
        self.seek_locked(position_secs).await
    }

    async fn seek_locked(&self, position_secs: u64) -> Result<()> {
        match &self.transport {
            CastTransport::Dlna => {
                let target = format_hms(position_secs);
                self.av_action_locked(
                    "Seek",
                    &format!(
                        "<InstanceID>0</InstanceID><Unit>REL_TIME</Unit><Target>{target}</Target>"
                    ),
                )
                .await?;
            }
            CastTransport::Chromecast(state) => {
                cast_timeout(
                    CAST_COMMAND_TIMEOUT,
                    "Chromecast seek",
                    state.seek(position_secs),
                )
                .await?;
            }
        }
        self.remember_position(position_secs);
        Ok(())
    }

    /// Renderers usually reject `Seek` while the new URI is still
    /// `TRANSITIONING`. Wait for a transport state that accepts a seek, then
    /// retry briefly instead of silently leaving playback at 00:00.
    ///
    /// Some renderers (notably BubbleUPnP's local renderer) stop playback if
    /// `Seek` arrives while paused. Resume, seek, and pause again in that
    /// case so a paused seek keeps both the position and the paused state.
    pub async fn seek_when_ready(&self, position_secs: u64) -> Result<()> {
        if matches!(self.transport, CastTransport::Chromecast(_)) {
            return self.seek(position_secs).await;
        }

        let deadline = tokio::time::Instant::now() + SEEK_READY_TIMEOUT;
        let mut last_error = None;

        loop {
            let state = match self.get_transport_info().await {
                Ok(info) => info.state,
                Err(err) => {
                    last_error = Some(err);
                    if tokio::time::Instant::now() >= deadline {
                        break;
                    }
                    tokio::time::sleep(Duration::from_millis(250)).await;
                    continue;
                }
            };

            tracing::debug!(
                "seek_when_ready: target={position_secs}s state={state} paused={}",
                state.contains("PAUSED")
            );

            if state.contains("PAUSED") {
                return self.seek_while_paused(position_secs).await;
            }

            if state.contains("PLAYING") || state.contains("STOPPED") {
                match self.seek(position_secs).await {
                    Ok(()) => return Ok(()),
                    Err(err) => last_error = Some(err),
                }
            }

            if tokio::time::Instant::now() >= deadline {
                break;
            }
            tokio::time::sleep(Duration::from_millis(250)).await;
        }

        if let Some(err) = last_error {
            return Err(err)
                .with_context(|| format!("renderer did not accept a seek to {position_secs}s"));
        }
        bail!("renderer was not ready for a seek to {position_secs}s")
    }

    async fn seek_while_paused(&self, position_secs: u64) -> Result<()> {
        self.play()
            .await
            .context("renderer did not resume for a paused seek")?;

        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        loop {
            let state = self.get_transport_info().await?.state;
            if state.contains("PLAYING") {
                break;
            }
            if tokio::time::Instant::now() >= deadline {
                bail!("renderer did not start playing before a paused seek (state {state})");
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }

        self.seek(position_secs).await.with_context(|| {
            format!("renderer did not accept a paused seek to {position_secs}s")
        })?;

        // Give the player a moment to apply the seek before pausing again.
        tokio::time::sleep(Duration::from_millis(300)).await;
        self.pause()
            .await
            .context("renderer did not pause after a paused seek")?;
        Ok(())
    }

    pub async fn get_transport_info(&self) -> Result<TransportInfo> {
        let _guard = self.io.lock().await;
        self.get_transport_info_locked().await
    }

    fn cached_position_info(&self) -> PositionInfo {
        let position = self.last_known_position_secs();
        let duration = self.last_known_duration_secs();
        PositionInfo {
            track: "1".to_string(),
            duration_secs: (duration > 0).then_some(duration),
            position_secs: (position > 0).then_some(position),
            rel_time: format_hms(position),
        }
    }

    fn chromecast_position_info(
        &self,
        entry: Option<&rust_cast::channels::media::StatusEntry>,
        offset: u64,
    ) -> PositionInfo {
        let position_secs = entry
            .and_then(|entry| entry.current_time)
            .map(|seconds| seconds.max(0.0).round() as u64 + offset);
        let duration_secs = entry
            .and_then(|entry| entry.media.as_ref())
            .and_then(|media| media.duration)
            .map(|seconds| seconds.max(0.0).round() as u64)
            .filter(|seconds| *seconds > 0)
            .or_else(|| {
                (self.last_known_duration_secs() > 0).then(|| self.last_known_duration_secs())
            });

        if let Some(position_secs) = position_secs {
            if position_secs > 0 || self.last_known_position_secs() == 0 {
                self.remember_position(position_secs);
            }
        }
        if let Some(duration_secs) = duration_secs {
            self.remember_duration(duration_secs);
        }

        PositionInfo {
            track: "1".to_string(),
            duration_secs,
            position_secs,
            rel_time: format_hms(position_secs.unwrap_or_default()),
        }
    }

    async fn get_transport_info_locked(&self) -> Result<TransportInfo> {
        if let CastTransport::Chromecast(state) = &self.transport {
            return match poll_chromecast_status(state).await? {
                ChromecastStatus::Active(entry) => Ok(TransportInfo {
                    state: chromecast::player_state_label(entry.player_state).to_string(),
                    status: "OK".to_string(),
                    speed: entry.playback_rate.to_string(),
                }),
                ChromecastStatus::Ended(_) => Ok(TransportInfo {
                    state: "IDLE".to_string(),
                    status: "OK".to_string(),
                    speed: String::new(),
                }),
            };
        }

        let response = self
            .av_action_locked("GetTransportInfo", "<InstanceID>0</InstanceID>")
            .await?;

        Ok(TransportInfo {
            state: response
                .get("CurrentTransportState")
                .cloned()
                .unwrap_or_default(),
            status: response
                .get("CurrentTransportStatus")
                .cloned()
                .unwrap_or_default(),
            speed: response.get("CurrentSpeed").cloned().unwrap_or_default(),
        })
    }

    pub async fn get_position_info(&self) -> Result<PositionInfo> {
        let _guard = self.io.lock().await;
        self.get_position_info_locked().await
    }

    async fn get_position_info_locked(&self) -> Result<PositionInfo> {
        if let CastTransport::Chromecast(state) = &self.transport {
            let offset = state.position_offset_secs();
            return match poll_chromecast_status(state).await? {
                ChromecastStatus::Active(entry) => {
                    Ok(self.chromecast_position_info(Some(&entry), offset))
                }
                ChromecastStatus::Ended(_) => Ok(self.cached_position_info()),
            };
        }

        let response = self
            .av_action_locked("GetPositionInfo", "<InstanceID>0</InstanceID>")
            .await?;

        let info = PositionInfo {
            track: response.get("Track").cloned().unwrap_or_default(),
            duration_secs: response
                .get("TrackDuration")
                .and_then(|value| parse_hms(value)),
            position_secs: response.get("RelTime").and_then(|value| parse_hms(value)),
            rel_time: response.get("RelTime").cloned().unwrap_or_default(),
        };

        if let Some(position_secs) = info.position_secs {
            // A renderer resets RelTime to zero on Stop. Do not let that
            // overwrite the last real clock while the cast is still active;
            // an explicit seek to zero records zero itself.
            if position_secs > 0 || self.last_known_position_secs() == 0 {
                self.remember_position(position_secs);
            }
        }
        if let Some(duration_secs) = info.duration_secs {
            self.remember_duration(duration_secs);
        }

        Ok(info)
    }

    fn unreachable_snapshot(&self) -> CastSnapshot {
        CastSnapshot {
            last_known_position_secs: self.last_known_position_secs(),
            status_ok: false,
            ..Default::default()
        }
    }

    /// One serialized poll for the HUD. Position and transport are read back
    /// to back so a control action cannot slip between them.
    pub async fn snapshot(&self) -> CastSnapshot {
        let _guard = match tokio::time::timeout(CAST_SNAPSHOT_TIMEOUT, self.io.lock()).await {
            Ok(guard) => guard,
            Err(_) => return self.unreachable_snapshot(),
        };
        match tokio::time::timeout(CAST_SNAPSHOT_TIMEOUT, self.snapshot_locked()).await {
            Ok(snapshot) => snapshot,
            Err(_) => self.unreachable_snapshot(),
        }
    }

    async fn snapshot_locked(&self) -> CastSnapshot {
        if let CastTransport::Chromecast(state) = &self.transport {
            return match poll_chromecast_status(state).await {
                Ok(ChromecastStatus::Active(entry)) => {
                    let offset = state.position_offset_secs();
                    let position = self.chromecast_position_info(Some(&entry), offset);
                    CastSnapshot {
                        position_secs: position.position_secs,
                        duration_secs: position.duration_secs,
                        rel_time: position.rel_time,
                        state: chromecast::player_state_label(entry.player_state).to_string(),
                        status: "OK".to_string(),
                        speed: entry.playback_rate.to_string(),
                        last_known_position_secs: self.last_known_position_secs(),
                        status_ok: true,
                        remote_ended: None,
                    }
                }
                Ok(ChromecastStatus::Ended(reason)) => {
                    let position = self.cached_position_info();
                    CastSnapshot {
                        position_secs: position.position_secs,
                        duration_secs: position.duration_secs,
                        rel_time: position.rel_time,
                        state: "IDLE".to_string(),
                        status: "OK".to_string(),
                        speed: String::new(),
                        last_known_position_secs: self.last_known_position_secs(),
                        status_ok: true,
                        remote_ended: Some(reason.into()),
                    }
                }
                Err(err) => {
                    tracing::debug!("cast status poll failed: {err:#}");
                    self.unreachable_snapshot()
                }
            };
        }

        let position = self.get_position_info_locked().await;
        let transport = self.get_transport_info_locked().await;

        if let Err(err) = &position {
            tracing::debug!("cast position poll failed: {err:#}");
        }
        if let Err(err) = &transport {
            tracing::debug!("cast transport poll failed: {err:#}");
        }

        let state = transport
            .as_ref()
            .map(|info| info.state.clone())
            .unwrap_or_default();
        let remote_ended = transport
            .as_ref()
            .ok()
            .and_then(|info| dlna_remote_end(&info.state));

        CastSnapshot {
            position_secs: position.as_ref().ok().and_then(|info| info.position_secs),
            duration_secs: position.as_ref().ok().and_then(|info| info.duration_secs),
            rel_time: position
                .as_ref()
                .map(|info| info.rel_time.clone())
                .unwrap_or_default(),
            state,
            status: transport
                .as_ref()
                .map(|info| info.status.clone())
                .unwrap_or_default(),
            speed: transport
                .as_ref()
                .map(|info| info.speed.clone())
                .unwrap_or_default(),
            last_known_position_secs: self.last_known_position_secs(),
            status_ok: position.is_ok() || transport.is_ok(),
            remote_ended,
        }
    }

    /// Read the renderer clock and send Stop in the same critical section.
    /// If the final read is unavailable or reset to zero, hand back the last
    /// position cached during polling or seeking.
    pub async fn stop_and_report(&self) -> Result<u64> {
        let _guard = match tokio::time::timeout(CAST_STOP_LOCK_TIMEOUT, self.io.lock()).await {
            Ok(guard) => guard,
            Err(_) => bail!("renderer poll did not finish before stop"),
        };
        let fresh = tokio::time::timeout(CAST_STATUS_TIMEOUT, self.get_position_info_locked())
            .await
            .ok()
            .and_then(|result| result.ok())
            .and_then(|info| info.position_secs);
        let position = handback_position(fresh, self.last_known_position_secs());
        self.stop_locked().await?;
        Ok(position)
    }

    pub fn supports_volume(&self) -> bool {
        self.device.supports_volume()
    }

    pub async fn get_volume(&self) -> Result<Option<u8>> {
        if !self.supports_volume() {
            return Ok(None);
        }
        let _guard = self.io.lock().await;
        if let CastTransport::Chromecast(state) = &self.transport {
            let volume = cast_timeout(
                CAST_COMMAND_TIMEOUT,
                "Chromecast volume read",
                state.get_volume(),
            )
            .await?;
            return Ok(volume
                .and_then(|volume| volume.level)
                .map(|level| (level * 100.0).round().clamp(0.0, 100.0) as u8));
        }
        let response = self
            .device
            .rendering_action(
                "GetVolume",
                "<InstanceID>0</InstanceID><Channel>Master</Channel>",
            )
            .await?;
        Ok(response
            .get("CurrentVolume")
            .and_then(|value| value.trim().parse::<u8>().ok()))
    }

    pub async fn set_volume(&self, volume: u8) -> Result<()> {
        if !self.supports_volume() {
            return Ok(());
        }
        let volume = volume.min(100);
        let _guard = self.io.lock().await;
        if let CastTransport::Chromecast(state) = &self.transport {
            cast_timeout(
                CAST_COMMAND_TIMEOUT,
                "Chromecast volume write",
                state.set_volume(f32::from(volume) / 100.0),
            )
            .await?;
            return Ok(());
        }
        self.device
            .rendering_action(
                "SetVolume",
                &format!(
                    "<InstanceID>0</InstanceID><Channel>Master</Channel><DesiredVolume>{volume}</DesiredVolume>"
                ),
            )
            .await?;
        Ok(())
    }

    pub async fn get_mute(&self) -> Result<Option<bool>> {
        if !self.supports_volume() {
            return Ok(None);
        }
        let _guard = self.io.lock().await;
        if let CastTransport::Chromecast(state) = &self.transport {
            let volume = cast_timeout(
                CAST_COMMAND_TIMEOUT,
                "Chromecast mute read",
                state.get_volume(),
            )
            .await?;
            return Ok(volume.and_then(|volume| volume.muted));
        }
        let response = self
            .device
            .rendering_action(
                "GetMute",
                "<InstanceID>0</InstanceID><Channel>Master</Channel>",
            )
            .await?;
        Ok(response
            .get("CurrentMute")
            .and_then(|value| parse_upnp_bool(value)))
    }

    pub async fn set_mute(&self, muted: bool) -> Result<()> {
        if !self.supports_volume() {
            return Ok(());
        }
        let _guard = self.io.lock().await;
        if let CastTransport::Chromecast(state) = &self.transport {
            cast_timeout(
                CAST_COMMAND_TIMEOUT,
                "Chromecast mute write",
                state.set_muted(muted),
            )
            .await?;
            return Ok(());
        }
        let desired = u8::from(muted);
        self.device
            .rendering_action(
                "SetMute",
                &format!(
                    "<InstanceID>0</InstanceID><Channel>Master</Channel><DesiredMute>{desired}</DesiredMute>"
                ),
            )
            .await?;
        Ok(())
    }
}

async fn poll_chromecast_status(state: &SharedChromecast) -> Result<ChromecastStatus> {
    cast_timeout(
        CAST_STATUS_TIMEOUT,
        "Chromecast status",
        state.poll_status(),
    )
    .await
}

fn dlna_remote_end(state: &str) -> Option<CastRemoteEnd> {
    let state = state.trim().to_ascii_uppercase();
    if state.contains("NO_MEDIA_PRESENT") || state.contains("STOPPED") {
        Some(CastRemoteEnd::Stopped)
    } else {
        None
    }
}

fn handback_position(fresh: Option<u64>, cached: u64) -> u64 {
    match fresh {
        Some(position) if position > 0 => position,
        _ if cached > 0 => cached,
        Some(position) => position,
        None => cached,
    }
}

fn parse_upnp_bool(value: &str) -> Option<bool> {
    match value.trim().to_ascii_lowercase().as_str() {
        "1" | "true" | "yes" => Some(true),
        "0" | "false" | "no" => Some(false),
        _ => None,
    }
}

#[derive(Debug, Default, Clone, Copy)]
pub struct CastManager;

impl CastManager {
    pub fn new() -> Self {
        Self
    }

    pub async fn discover_devices(&self, timeout: Duration) -> Result<Vec<CastDevice>> {
        discover_devices(timeout).await
    }

    /// Discover renderers while reporting each cumulative device list as soon
    /// as something is found. Continues until `timeout` expires or `cancel` is
    /// triggered.
    pub async fn discover_devices_streaming<F>(
        &self,
        timeout: Duration,
        cancel: CastDiscoveryCancel,
        on_devices: F,
    ) -> Result<Vec<CastDevice>>
    where
        F: FnMut(&[CastDevice]),
    {
        discover_devices_streaming(timeout, cancel, on_devices).await
    }

    pub async fn discover_dlna_devices(&self, timeout: Duration) -> Result<Vec<CastDevice>> {
        discover_dlna_devices(timeout).await
    }

    pub async fn discover_chromecast_devices(&self, timeout: Duration) -> Result<Vec<CastDevice>> {
        discover_chromecast_devices(timeout).await
    }

    pub async fn device_from_location(&self, location: &str) -> Result<CastDevice> {
        device_from_location(location).await
    }

    pub async fn connect(&self, device: &CastDevice) -> Result<CastSession> {
        match device.protocol {
            CastProtocol::Dlna => Ok(dlna_session(device.clone())),
            CastProtocol::Chromecast => {
                let state = Arc::new(ChromecastState::launch(device).await?);
                Ok(chromecast_session(device.clone(), state))
            }
        }
    }

    pub async fn cast_url(
        &self,
        device: &CastDevice,
        stream_url: &str,
        title: &str,
        mime_type: &str,
        details: &MediaDetails,
    ) -> Result<CastSession> {
        self.cast_url_with_options(
            device,
            stream_url,
            title,
            mime_type,
            details,
            CastLoadOptions::default(),
        )
        .await
    }

    fn chromecast_load_plan(stream_url: &str, start: u64, remux: bool) -> (String, f64, u64) {
        if remux && start > 0 {
            // A remuxed save is a chunked stream the receiver cannot seek.
            // Start the remux source at the requested timestamp and keep the
            // receiver on a zero-based timeline; status adds the offset back.
            tracing::info!(start, "chromecast: remuxed stream starting at offset");
            (with_start_param(stream_url, start), 0.0, start)
        } else {
            (stream_url.to_string(), start as f64, 0)
        }
    }

    pub async fn cast_url_with_options(
        &self,
        device: &CastDevice,
        stream_url: &str,
        title: &str,
        mime_type: &str,
        details: &MediaDetails,
        options: CastLoadOptions,
    ) -> Result<CastSession> {
        match device.protocol {
            CastProtocol::Dlna => {
                let args = build_set_av_transport_uri_args(stream_url, title, mime_type, details);
                device.action("SetAVTransportURI", &args).await?;
                let session = dlna_session(device.clone());
                session.play().await?;
                if options.start_position_secs > 0 {
                    if let Err(err) = session.seek_when_ready(options.start_position_secs).await {
                        tracing::warn!(
                            start = options.start_position_secs,
                            "cast started but could not seek to start position: {err:#}"
                        );
                        session.set_start_warning(format!(
                            "The TV rejected the start position: {err}"
                        ));
                    }
                }
                Ok(session)
            }
            CastProtocol::Chromecast => {
                let state = Arc::new(ChromecastState::launch(device).await?);
                let CastLoadOptions {
                    start_position_secs: start,
                    subtitle_url,
                    subtitle_name,
                    subtitle_language,
                    remux,
                } = options;
                let (stream_url, current_time, offset) =
                    Self::chromecast_load_plan(stream_url, start, remux);
                let subtitle_url = subtitle_url.map(|url| {
                    if remux && start > 0 {
                        with_start_param(&url, start)
                    } else {
                        url
                    }
                });
                let tracks = subtitle_url
                    .map(|url| {
                        vec![chromecast::track(
                            1,
                            url,
                            subtitle_name.as_deref().unwrap_or("Subtitles"),
                            subtitle_language.as_deref().unwrap_or("und"),
                        )]
                    })
                    .unwrap_or_default();
                let active_track_ids = if tracks.is_empty() {
                    Vec::new()
                } else {
                    vec![1]
                };
                let media = ChromecastMedia {
                    content_id: stream_url.clone(),
                    title: title.to_string(),
                    content_type: "video/mp4".to_string(),
                    duration_secs: details.duration_secs.map(|seconds| seconds as f32),
                    tracks,
                    active_track_ids,
                    remux,
                };
                state.load(media, current_time, true).await?;
                state.set_position_offset_secs(offset);
                Ok(chromecast_session(device.clone(), state))
            }
        }
    }
}

fn dlna_session(device: CastDevice) -> CastSession {
    CastSession {
        device,
        transport: CastTransport::Dlna,
        paused: AtomicBool::new(false),
        last_position_secs: AtomicU64::new(0),
        last_duration_secs: AtomicU64::new(0),
        io: Arc::new(tokio::sync::Mutex::new(())),
        start_warning: std::sync::Mutex::new(None),
    }
}

fn chromecast_session(device: CastDevice, state: SharedChromecast) -> CastSession {
    CastSession {
        device,
        transport: CastTransport::Chromecast(state),
        paused: AtomicBool::new(false),
        last_position_secs: AtomicU64::new(0),
        last_duration_secs: AtomicU64::new(0),
        io: Arc::new(tokio::sync::Mutex::new(())),
        start_warning: std::sync::Mutex::new(None),
    }
}

pub async fn discover_devices(timeout: Duration) -> Result<Vec<CastDevice>> {
    discover_devices_streaming(timeout, CastDiscoveryCancel::new(), |_| {}).await
}

pub async fn discover_devices_streaming<F>(
    timeout: Duration,
    cancel: CastDiscoveryCancel,
    on_devices: F,
) -> Result<Vec<CastDevice>>
where
    F: FnMut(&[CastDevice]),
{
    let deadline = tokio::time::Instant::now() + timeout;
    let (tx, rx) = tokio::sync::mpsc::unbounded_channel();

    let dlna_tx = tx.clone();
    let dlna_cancel = cancel.clone();
    tokio::spawn(async move {
        let result = discover_dlna_streaming(deadline, dlna_cancel, dlna_tx.clone()).await;
        let error = result
            .err()
            .map(|err| format!("DLNA discovery failed: {err:#}"));
        let _ = dlna_tx.send(DiscoveryEvent::Finished { error });
    });

    let chromecast_tx = tx.clone();
    let chromecast_cancel = cancel.clone();
    tokio::spawn(async move {
        let blocking_tx = chromecast_tx.clone();
        let result = tokio::task::spawn_blocking(move || {
            discover_chromecast_blocking_streaming(deadline, chromecast_cancel, blocking_tx)
        })
        .await;
        let error = match result {
            Ok(Ok(())) => None,
            Ok(Err(err)) => Some(format!("Chromecast discovery failed: {err:#}")),
            Err(err) => Some(format!("Chromecast discovery failed: {err}")),
        };
        let _ = chromecast_tx.send(DiscoveryEvent::Finished { error });
    });

    drop(tx);
    run_discovery_stream(deadline, cancel, 2, rx, on_devices).await
}

pub async fn discover_dlna_devices(timeout: Duration) -> Result<Vec<CastDevice>> {
    let deadline = tokio::time::Instant::now() + timeout;
    let cancel = CastDiscoveryCancel::new();
    let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
    let task_tx = tx.clone();
    let task_cancel = cancel.clone();
    tokio::spawn(async move {
        let result = discover_dlna_streaming(deadline, task_cancel, task_tx.clone()).await;
        let error = result
            .err()
            .map(|err| format!("DLNA discovery failed: {err:#}"));
        let _ = task_tx.send(DiscoveryEvent::Finished { error });
    });
    drop(tx);
    run_discovery_stream(deadline, cancel, 1, rx, |_| {}).await
}

pub async fn discover_chromecast_devices(timeout: Duration) -> Result<Vec<CastDevice>> {
    let deadline = tokio::time::Instant::now() + timeout;
    let cancel = CastDiscoveryCancel::new();
    let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
    let task_tx = tx.clone();
    let task_cancel = cancel.clone();
    tokio::spawn(async move {
        let blocking_tx = task_tx.clone();
        let result = tokio::task::spawn_blocking(move || {
            discover_chromecast_blocking_streaming(deadline, task_cancel, blocking_tx)
        })
        .await;
        let error = match result {
            Ok(Ok(())) => None,
            Ok(Err(err)) => Some(format!("Chromecast discovery failed: {err:#}")),
            Err(err) => Some(format!("Chromecast discovery failed: {err}")),
        };
        let _ = task_tx.send(DiscoveryEvent::Finished { error });
    });
    drop(tx);
    run_discovery_stream(deadline, cancel, 1, rx, |_| {}).await
}

async fn run_discovery_stream<F>(
    deadline: tokio::time::Instant,
    cancel: CastDiscoveryCancel,
    source_count: usize,
    mut rx: tokio::sync::mpsc::UnboundedReceiver<DiscoveryEvent>,
    mut on_devices: F,
) -> Result<Vec<CastDevice>>
where
    F: FnMut(&[CastDevice]),
{
    // Give tasks a brief moment past the scan deadline to report their final
    // status; the protocol loops themselves stop at `deadline`.
    let hard_deadline = deadline + Duration::from_millis(100);
    let mut remaining = source_count;
    let mut devices = Vec::new();
    let mut seen = HashSet::new();
    let mut errors = Vec::new();
    let mut cancelled = false;

    while remaining > 0 {
        let event = tokio::select! {
            biased;
            _ = cancel.cancelled() => {
                cancelled = true;
                break;
            }
            _ = tokio::time::sleep_until(hard_deadline) => break,
            event = rx.recv() => event,
        };
        let Some(event) = event else {
            break;
        };
        match event {
            DiscoveryEvent::Device(device) => {
                if seen.insert((device.protocol, device.udn.clone())) {
                    devices.push(device);
                    on_devices(&devices);
                }
            }
            DiscoveryEvent::Finished { error } => {
                remaining = remaining.saturating_sub(1);
                if let Some(error) = error {
                    errors.push(error);
                }
            }
        }
    }

    // Tell any task still running (timeout or user cancellation) to stop.
    cancel.cancel();

    if devices.is_empty() && !cancelled && !errors.is_empty() {
        bail!("{}", errors.join("; "));
    }

    Ok(devices)
}

async fn discover_dlna_streaming(
    deadline: tokio::time::Instant,
    cancel: CastDiscoveryCancel,
    tx: tokio::sync::mpsc::UnboundedSender<DiscoveryEvent>,
) -> Result<()> {
    // Search both SSDP targets concurrently. A renderer that only answers the
    // MediaRenderer device search is still found, and the whole scan stays
    // within one timeout instead of potentially running two back-to-back.
    let av_transport = SearchTarget::URN(AV_TRANSPORT.clone());
    let media_renderer = SearchTarget::URN(MEDIA_RENDERER.clone());
    let (av, renderer) = tokio::join!(
        discover_target_streaming(&av_transport, deadline, &cancel, &tx),
        discover_target_streaming(&media_renderer, deadline, &cancel, &tx),
    );
    match (av, renderer) {
        (Ok(_), Ok(_)) => Ok(()),
        (Err(err), Ok(_)) | (Ok(_), Err(err)) if cancel.is_cancelled() => {
            tracing::debug!("DLNA discovery cancelled: {err:#}");
            Ok(())
        }
        (Err(err), Ok(_)) | (Ok(_), Err(err)) => Err(err),
        (Err(first), Err(_)) => Err(first),
    }
}

async fn discover_target_streaming(
    search_target: &SearchTarget,
    deadline: tokio::time::Instant,
    cancel: &CastDiscoveryCancel,
    tx: &tokio::sync::mpsc::UnboundedSender<DiscoveryEvent>,
) -> Result<usize> {
    const EXTRA_KEYS: &[&str] = &["UDN"];

    if cancel.is_cancelled() {
        return Ok(0);
    }
    let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
    if remaining.is_zero() {
        return Ok(0);
    }

    let stream = tokio::select! {
        biased;
        _ = cancel.cancelled() => return Ok(0),
        result = rupnp::discover_with_properties(search_target, remaining, None, EXTRA_KEYS) => {
            result.context("SSDP discovery failed")?
        }
    };
    let mut stream = std::pin::pin!(stream);
    let mut seen = HashSet::new();
    let mut found = 0;

    loop {
        let next = tokio::select! {
            biased;
            _ = cancel.cancelled() => break,
            next = stream.next() => next,
        };
        let Some(result) = next else {
            break;
        };
        let device = match result {
            Ok(device) => device,
            Err(err) => {
                tracing::debug!("skipping UPnP device: {err:#}");
                continue;
            }
        };

        let Some(device) = cast_device_from_device(device) else {
            continue;
        };

        if !seen.insert(device.udn.clone()) {
            continue;
        }

        found += 1;
        if tx.send(DiscoveryEvent::Device(device)).is_err() {
            break;
        }
    }

    Ok(found)
}

fn discover_chromecast_blocking_streaming(
    deadline: tokio::time::Instant,
    cancel: CastDiscoveryCancel,
    tx: tokio::sync::mpsc::UnboundedSender<DiscoveryEvent>,
) -> Result<()> {
    let daemon = mdns_sd::ServiceDaemon::new().context("failed to start mDNS discovery")?;
    let predicate = mdns_sd::IfPredicate::new(|interface| {
        let name = interface.name.as_str();
        name == "lo"
            || name.starts_with("docker")
            || name.starts_with("br-")
            || name.starts_with("veth")
            || name.starts_with("virbr")
    });
    if let Err(err) = daemon.disable_interface(mdns_sd::IfKind::Predicate(predicate)) {
        tracing::debug!("could not filter mDNS interfaces: {err}");
    }

    let receiver = daemon
        .browse("_googlecast._tcp.local.")
        .context("failed to browse for Chromecast devices")?;
    let mut seen = HashSet::new();
    let mut found = 0;

    loop {
        if cancel.is_cancelled() {
            break;
        }
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            break;
        }
        // Slice the wait so a cancelled scan shuts the mDNS daemon down
        // promptly instead of blocking for the whole timeout.
        let wait = remaining.min(Duration::from_millis(100));
        let event = match receiver.recv_timeout(wait) {
            Ok(event) => event,
            Err(_) if receiver.is_disconnected() => break,
            Err(_) => continue,
        };
        let mdns_sd::ServiceEvent::ServiceResolved(service) = event else {
            continue;
        };
        if !service.is_valid() {
            continue;
        }

        let addresses = service.get_addresses_v4();
        let Some(ip) = addresses
            .iter()
            .copied()
            .find(|ip| crate::torrent::lan::is_usable_lan_ipv4(*ip))
        else {
            tracing::debug!(
                "chromecast discovery: ignored {:?} because it has no usable LAN IPv4 ({addresses:?})",
                service.get_fullname()
            );
            continue;
        };
        let port = service.get_port();
        let udn = service
            .get_property_val_str("id")
            .filter(|value| !value.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| service.get_fullname().to_string());
        if !seen.insert(udn.clone()) {
            continue;
        }
        let friendly_name = service
            .get_property_val_str("fn")
            .filter(|value| !value.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| udn.clone());

        tracing::info!(
            "chromecast discovery: resolved {:?} at {ip}:{port} id={udn}",
            friendly_name
        );
        found += 1;
        let device = CastDevice {
            friendly_name,
            udn,
            location: format!("chromecast://{ip}:{port}"),
            device_type: "Google Cast".to_string(),
            protocol: CastProtocol::Chromecast,
            device: None,
            service: None,
            rendering_control: None,
            chromecast_host: Some(ip.to_string()),
            chromecast_port: Some(port),
        };
        if tx.send(DiscoveryEvent::Device(device)).is_err() {
            break;
        }
    }

    let _ = daemon.shutdown();
    tracing::info!("chromecast discovery: found {} device(s)", found);
    Ok(())
}

pub async fn device_from_location(location: &str) -> Result<CastDevice> {
    if let Some((host, port)) = parse_chromecast_location(location) {
        return Ok(CastDevice {
            friendly_name: format!("Chromecast at {host}:{port}"),
            udn: format!("chromecast:{host}:{port}"),
            location: format!("chromecast://{host}:{port}"),
            device_type: "Google Cast".to_string(),
            protocol: CastProtocol::Chromecast,
            device: None,
            service: None,
            rendering_control: None,
            chromecast_host: Some(host),
            chromecast_port: Some(port),
        });
    }

    let uri = location
        .parse::<rupnp::http::Uri>()
        .with_context(|| format!("invalid renderer location {location:?}"))?;
    let device = Device::from_url_and_properties(uri, &["UDN"])
        .await
        .with_context(|| format!("failed to read renderer description from {location}"))?;

    cast_device_from_device(device)
        .with_context(|| format!("{location} exposes no AVTransport service"))
}

fn parse_chromecast_location(location: &str) -> Option<(String, u16)> {
    let rest = location
        .strip_prefix("chromecast://")
        .or_else(|| location.strip_prefix("cast://"))?;
    let rest = rest.trim_end_matches('/');
    let (host, port) = match rest.rsplit_once(':') {
        Some((host, port)) => (host, port.parse().ok()?),
        None => (rest, 8009),
    };
    let host = host.trim_start_matches('[').trim_end_matches(']');
    if host.is_empty() {
        return None;
    }
    Some((host.to_string(), port))
}

fn cast_device_from_device(device: Device) -> Option<CastDevice> {
    let service = device.find_service(&AV_TRANSPORT).cloned()?;
    let rendering_control = device.find_service(&RENDERING_CONTROL).cloned();

    let udn = device
        .get_extra_property("UDN")
        .map(str::to_string)
        .filter(|udn| !udn.is_empty())
        .unwrap_or_else(|| device.url().to_string());

    let friendly_name = if device.friendly_name().is_empty() {
        device.url().to_string()
    } else {
        device.friendly_name().to_string()
    };

    Some(CastDevice {
        friendly_name,
        udn,
        location: device.url().to_string(),
        device_type: device.device_type().to_string(),
        protocol: CastProtocol::Dlna,
        device: Some(device),
        service: Some(service),
        rendering_control,
        chromecast_host: None,
        chromecast_port: None,
    })
}

#[cfg(test)]
mod tests {
    use super::{
        dlna_remote_end, handback_position, parse_chromecast_location, parse_upnp_bool,
        CastManager, CastProtocol, CastRemoteEnd,
    };
    use std::str::FromStr;

    #[test]
    fn upnp_bool_accepts_common_spellings() {
        assert_eq!(parse_upnp_bool("1"), Some(true));
        assert_eq!(parse_upnp_bool("true"), Some(true));
        assert_eq!(parse_upnp_bool(" YES "), Some(true));
        assert_eq!(parse_upnp_bool("0"), Some(false));
        assert_eq!(parse_upnp_bool("false"), Some(false));
        assert_eq!(parse_upnp_bool("No\n"), Some(false));
        assert_eq!(parse_upnp_bool(""), None);
        assert_eq!(parse_upnp_bool("2"), None);
    }

    #[test]
    fn dlna_stopped_states_mean_the_renderer_left_playback() {
        assert_eq!(dlna_remote_end("STOPPED"), Some(CastRemoteEnd::Stopped));
        assert_eq!(
            dlna_remote_end("NO_MEDIA_PRESENT"),
            Some(CastRemoteEnd::Stopped)
        );
        assert_eq!(dlna_remote_end("PLAYING"), None);
        assert_eq!(dlna_remote_end("PAUSED_PLAYBACK"), None);
        assert_eq!(dlna_remote_end("TRANSITIONING"), None);
        assert_eq!(dlna_remote_end(""), None);
    }

    #[test]
    fn stop_handback_keeps_the_last_real_position() {
        assert_eq!(handback_position(Some(321), 120), 321);
        assert_eq!(handback_position(Some(0), 120), 120);
        assert_eq!(handback_position(None, 120), 120);
        assert_eq!(handback_position(Some(0), 0), 0);
        assert_eq!(handback_position(None, 0), 0);
    }
    #[test]
    fn chromecast_locations_accept_scheme_host_and_port() {
        assert_eq!(
            parse_chromecast_location("chromecast://192.168.1.20:8009"),
            Some(("192.168.1.20".to_string(), 8009))
        );
        assert_eq!(
            parse_chromecast_location("cast://tv.local"),
            Some(("tv.local".to_string(), 8009))
        );
        assert_eq!(
            parse_chromecast_location("chromecast://[fe80::1]:8009/"),
            Some(("fe80::1".to_string(), 8009))
        );
        assert_eq!(
            parse_chromecast_location("http://192.168.1.20:49152/"),
            None
        );
        assert_eq!(parse_chromecast_location("chromecast://"), None);
    }

    #[test]
    fn remuxed_chromecast_loads_from_offset() {
        let (url, current_time, offset) =
            CastManager::chromecast_load_plan("http://tv/stream.mp4?audio=3", 90, true);
        assert_eq!(url, "http://tv/stream.mp4?audio=3&start=90");
        assert_eq!(current_time, 0.0);
        assert_eq!(offset, 90);
    }

    #[test]
    fn remuxed_chromecast_without_offset_loads_from_zero() {
        let (url, current_time, offset) =
            CastManager::chromecast_load_plan("http://tv/stream.mp4", 0, true);
        assert_eq!(url, "http://tv/stream.mp4");
        assert_eq!(current_time, 0.0);
        assert_eq!(offset, 0);
    }

    #[test]
    fn direct_chromecast_loads_use_the_receiver_seek() {
        let (url, current_time, offset) =
            CastManager::chromecast_load_plan("http://tv/stream.mp4", 90, false);
        assert_eq!(url, "http://tv/stream.mp4");
        assert_eq!(current_time, 90.0);
        assert_eq!(offset, 0);
    }

    #[test]
    fn cast_protocol_round_trips_through_strings() {
        assert_eq!(CastProtocol::from_str("dlna").unwrap(), CastProtocol::Dlna);
        assert_eq!(
            CastProtocol::from_str("Chromecast").unwrap(),
            CastProtocol::Chromecast
        );
        assert_eq!(
            CastProtocol::from_str("cast").unwrap(),
            CastProtocol::Chromecast
        );
        assert!(CastProtocol::from_str("airplay").is_err());
    }
}
