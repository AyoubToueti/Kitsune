use std::sync::atomic::{AtomicI32, AtomicU64, Ordering};
use std::sync::Arc;

use anyhow::{bail, Context, Result};
use parking_lot::Mutex;
use rust_cast::channels::media::{
    GenericMediaMetadata, IdleReason, LoadOptions, Media, Metadata, PlayerState, StatusEntry, Track,
};
use rust_cast::channels::receiver::{Application, CastDeviceApp, Volume as CastVolume};
use rust_cast::CastDevice as RustCastDevice;

use super::CastDevice;

#[derive(Debug, Clone)]
pub(crate) struct ChromecastMedia {
    pub content_id: String,
    pub title: String,
    pub content_type: String,
    pub duration_secs: Option<f32>,
    pub tracks: Vec<Track>,
    pub active_track_ids: Vec<u16>,
    pub remux: bool,
}

impl ChromecastMedia {
    fn cast_media(&self) -> Media {
        Media {
            content_id: self.content_id.clone(),
            stream_type: rust_cast::channels::media::StreamType::Buffered,
            content_type: self.content_type.clone(),
            metadata: Some(Metadata::Generic(GenericMediaMetadata {
                title: Some(self.title.clone()),
                ..GenericMediaMetadata::default()
            })),
            duration: self.duration_secs,
            tracks: self.tracks.clone(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ChromecastEndReason {
    AppClosed,
    SessionGone,
    Idle(IdleReason),
}

#[derive(Debug, Clone)]
pub(crate) enum ChromecastStatus {
    Active(StatusEntry),
    Ended(ChromecastEndReason),
}

#[derive(Debug)]
pub(crate) struct ChromecastState {
    host: String,
    port: u16,
    app: Application,
    media_session_id: AtomicI32,
    media: Mutex<Option<ChromecastMedia>>,
    position_offset_secs: AtomicU64,
}

impl ChromecastState {
    pub(crate) async fn launch(device: &CastDevice) -> Result<Self> {
        let (host, port) = device
            .chromecast_addr()
            .context("Chromecast device has no host address")?;
        tracing::info!("chromecast: connecting to {host}:{port}");
        let (host, app) = tokio::task::spawn_blocking(move || -> Result<(String, Application)> {
            let cast = RustCastDevice::connect_without_host_verification(host.clone(), port)
                .with_context(|| format!("failed to open Cast TLS connection to {host}:{port}"))?;
            tracing::debug!("chromecast: TLS connection established; opening receiver channel");
            cast.connection
                .connect("receiver-0")
                .context("failed to open the Cast receiver virtual connection")?;
            tracing::info!("chromecast: launching Default Media Receiver");
            let app = cast
                .receiver
                .launch_app(&CastDeviceApp::DefaultMediaReceiver)
                .context("Default Media Receiver refused to launch")?;
            tracing::info!(
                "chromecast: receiver launched session={} transport={}",
                app.session_id,
                app.transport_id
            );
            Ok((host, app))
        })
        .await
        .context("Chromecast launch task failed")??;

        Ok(Self {
            host,
            port,
            app,
            media_session_id: AtomicI32::new(-1),
            media: Mutex::new(None),
            position_offset_secs: AtomicU64::new(0),
        })
    }

    pub(crate) fn position_offset_secs(&self) -> u64 {
        self.position_offset_secs.load(Ordering::Relaxed)
    }

    pub(crate) fn set_position_offset_secs(&self, seconds: u64) {
        self.position_offset_secs.store(seconds, Ordering::Relaxed);
    }

    pub(crate) fn media_session_id(&self) -> i32 {
        self.media_session_id.load(Ordering::Relaxed)
    }

    pub(crate) fn media(&self) -> Option<ChromecastMedia> {
        self.media.lock().clone()
    }

    pub(crate) async fn load(
        &self,
        media: ChromecastMedia,
        current_time: f64,
        autoplay: bool,
    ) -> Result<()> {
        let host = self.host.clone();
        let port = self.port;
        let transport = self.app.transport_id.clone();
        let session = self.app.session_id.clone();
        let request = media.cast_media();
        let active_track_ids = if media.active_track_ids.is_empty() {
            None
        } else {
            Some(media.active_track_ids.clone())
        };

        tracing::info!(
            "chromecast: loading media title={:?} type={} remux={} start={current_time} autoplay={autoplay} tracks={} active_tracks={:?}",
            media.title,
            media.content_type,
            media.remux,
            media.tracks.len(),
            media.active_track_ids
        );
        let status = tokio::task::spawn_blocking(move || -> Result<_> {
            let cast = RustCastDevice::connect_without_host_verification(host.clone(), port)
                .with_context(|| format!("failed to open Cast TLS connection to {host}:{port}"))?;
            cast.connection
                .connect(transport.clone())
                .context("failed to open the Cast media transport connection")?;
            cast.media
                .load_with_opts(
                    transport,
                    session,
                    &request,
                    LoadOptions {
                        current_time,
                        autoplay,
                        active_track_ids,
                    },
                )
                .context("Cast LOAD failed")
        })
        .await
        .context("Chromecast load task failed")??;

        let entry = status
            .entries
            .first()
            .context("Chromecast returned no media status after LOAD")?;
        tracing::info!(
            "chromecast: LOAD accepted session={} state={} idle={:?} subtitle_tracks={}",
            entry.media_session_id,
            player_state_label(entry.player_state),
            entry.idle_reason,
            entry.media.as_ref().map_or(0, |media| media.tracks.len())
        );
        self.media_session_id
            .store(entry.media_session_id, Ordering::Relaxed);
        *self.media.lock() = Some(media);
        Ok(())
    }

    pub(crate) async fn play(&self) -> Result<()> {
        let id = self.require_session_id()?;
        self.with_media(move |cast, transport| cast.media.play(transport, id))
            .await
            .map(|_| ())
    }

    pub(crate) async fn pause(&self) -> Result<()> {
        let id = self.require_session_id()?;
        self.with_media(move |cast, transport| cast.media.pause(transport, id))
            .await
            .map(|_| ())
    }

    pub(crate) async fn stop(&self) -> Result<()> {
        let id = self.media_session_id();
        if id < 0 {
            *self.media.lock() = None;
            return Ok(());
        }
        let result = self
            .with_media(move |cast, transport| cast.media.stop(transport, id))
            .await;
        match result {
            Ok(_) => {
                self.media_session_id.store(-1, Ordering::Relaxed);
                *self.media.lock() = None;
                Ok(())
            }
            Err(err) if is_stale_media_session(&err) => {
                // The receiver drops the media session when playback fails (for
                // example when the torrent starves). The user's Stop must still
                // end the local cast instead of surfacing an error and keeping the
                // overlay up forever.
                tracing::info!(
                    "chromecast: media session {id} already ended; treating STOP as complete"
                );
                self.media_session_id.store(-1, Ordering::Relaxed);
                *self.media.lock() = None;
                Ok(())
            }
            Err(err) => Err(err),
        }
    }

    pub(crate) async fn seek(&self, position_secs: u64) -> Result<()> {
        let media = self
            .media()
            .context("Chromecast has no loaded media to seek")?;

        if media.remux {
            bail!("seeking is not supported for a converted Chromecast stream");
        }

        let id = self.require_session_id()?;
        let position = position_secs as f32;
        self.with_media(move |cast, transport| cast.media.seek(transport, id, Some(position), None))
            .await
            .map(|_| ())
    }

    pub(crate) async fn poll_status(&self) -> Result<ChromecastStatus> {
        let id = self.media_session_id();
        if id < 0 {
            return Ok(ChromecastStatus::Ended(ChromecastEndReason::SessionGone));
        }

        let host = self.host.clone();
        let port = self.port;
        let transport = self.app.transport_id.clone();
        let session_id = self.app.session_id.clone();
        let status = tokio::task::spawn_blocking(move || -> Result<ChromecastStatus> {
            let cast = RustCastDevice::connect_without_host_verification(host, port)
                .map_err(|err| anyhow::anyhow!("Chromecast status connect failed: {err}"))?;
            // The receiver channel must be opened before GET_STATUS; the
            // device ignores requests from an unconnected sender and the
            // call blocks until the socket timeout.
            cast.connection
                .connect("receiver-0")
                .map_err(|err| anyhow::anyhow!("Chromecast receiver connect failed: {err}"))?;
            // Check the receiver first: the media transport belongs to the
            // launched app, and once the TV closes that app the transport can
            // stop answering for a long time. receiver-0 is always present.
            let receiver = cast
                .receiver
                .get_status()
                .map_err(|err| anyhow::anyhow!("Chromecast receiver status failed: {err}"))?;
            if !receiver
                .applications
                .iter()
                .any(|app| app.session_id == session_id)
            {
                return Ok(ChromecastStatus::Ended(ChromecastEndReason::AppClosed));
            }

            cast.connection.connect(transport.clone()).map_err(|err| {
                anyhow::anyhow!("Chromecast media transport connect failed: {err}")
            })?;
            // Query all media sessions and pick ours locally. Some receivers
            // (this Google TV build included) answer a GET_STATUS carrying an
            // explicit mediaSessionId with INVALID_MEDIA_SESSION_ID even
            // though the id came from their own LOAD reply. Omitting the id is
            // accepted everywhere and keeps polling/stop working.
            let status = cast
                .media
                .get_status(transport, None)
                .map_err(|err| anyhow::anyhow!("Chromecast media status failed: {err}"))?;

            let mut entries = status.entries;
            // Prefer our session id, but keep the old fallback to the first
            // entry for receivers that do not echo the id back. The backend
            // requires two consecutive ended observations, so a brief idle
            // transition cannot end a healthy cast on its own.
            let entry = entries
                .iter()
                .position(|entry| entry.media_session_id == id)
                .map(|index| entries.swap_remove(index))
                .or_else(|| entries.into_iter().next());
            let Some(entry) = entry else {
                return Ok(ChromecastStatus::Ended(ChromecastEndReason::SessionGone));
            };
            if let Some(reason) = idle_end_reason(&entry) {
                return Ok(ChromecastStatus::Ended(reason));
            }
            Ok(ChromecastStatus::Active(entry))
        })
        .await
        .context("Chromecast status task failed")??;

        Ok(status)
    }

    pub(crate) async fn get_volume(&self) -> Result<Option<CastVolume>> {
        self.with_receiver(|cast| cast.receiver.get_status())
            .await
            .map(|status| Some(status.volume))
    }

    pub(crate) async fn set_volume(&self, level: f32) -> Result<()> {
        self.with_receiver(move |cast| cast.receiver.set_volume(CastVolume::from(level)))
            .await
            .map(|_| ())
    }

    pub(crate) async fn set_muted(&self, muted: bool) -> Result<()> {
        self.with_receiver(move |cast| {
            let status = cast.receiver.get_status()?;
            let level = status.volume.level.unwrap_or(1.0);
            cast.receiver.set_volume(CastVolume::from((level, muted)))
        })
        .await
        .map(|_| ())
    }

    fn require_session_id(&self) -> Result<i32> {
        let id = self.media_session_id();
        if id < 0 {
            bail!("Chromecast has no active media session");
        }
        Ok(id)
    }

    async fn with_media<T, F>(&self, operation: F) -> Result<T>
    where
        T: Send + 'static,
        F: FnOnce(&RustCastDevice<'_>, String) -> Result<T, rust_cast::errors::Error>
            + Send
            + 'static,
    {
        let host = self.host.clone();
        let port = self.port;
        let transport = self.app.transport_id.clone();
        tokio::task::spawn_blocking(move || {
            let cast = RustCastDevice::connect_without_host_verification(host, port)?;
            cast.connection.connect(transport.clone())?;
            operation(&cast, transport)
        })
        .await
        .context("Chromecast command task failed")?
        .map_err(|err| anyhow::anyhow!("Chromecast command failed: {err}"))
    }

    async fn with_receiver<T, F>(&self, operation: F) -> Result<T>
    where
        T: Send + 'static,
        F: FnOnce(&RustCastDevice<'_>) -> Result<T, rust_cast::errors::Error> + Send + 'static,
    {
        let host = self.host.clone();
        let port = self.port;
        tokio::task::spawn_blocking(move || {
            let cast = RustCastDevice::connect_without_host_verification(host, port)?;
            cast.connection.connect("receiver-0")?;
            operation(&cast)
        })
        .await
        .context("Chromecast receiver task failed")?
        .map_err(|err| anyhow::anyhow!("Chromecast receiver command failed: {err}"))
    }
}

fn is_stale_media_session(err: &anyhow::Error) -> bool {
    err.chain()
        .any(|cause| cause.to_string().contains("INVALID_MEDIA_SESSION_ID"))
}

fn idle_end_reason(entry: &StatusEntry) -> Option<ChromecastEndReason> {
    if entry.player_state != PlayerState::Idle || entry.extended_status.is_some() {
        return None;
    }
    // Some receivers omit idleReason on an idle media session. The backend
    // confirms the condition across two polls after playback was seen active,
    // so a plain IDLE reading is safe to treat as a stopped session.
    Some(
        entry
            .idle_reason
            .map(ChromecastEndReason::Idle)
            .unwrap_or(ChromecastEndReason::Idle(IdleReason::Cancelled)),
    )
}

pub(crate) fn player_state_label(state: PlayerState) -> &'static str {
    match state {
        PlayerState::Idle => "IDLE",
        PlayerState::Playing => "PLAYING",
        PlayerState::Buffering => "BUFFERING",
        PlayerState::Paused => "PAUSED",
    }
}

pub(crate) fn track(id: u16, url: String, name: &str, language: &str) -> Track {
    Track {
        track_id: id,
        track_type: "TEXT".to_string(),
        track_content_id: url,
        track_content_type: "text/vtt".to_string(),
        subtype: Some("SUBTITLES".to_string()),
        name: Some(name.to_string()),
        language: Some(language.to_string()),
    }
}

pub(crate) type SharedChromecast = Arc<ChromecastState>;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stale_media_session_is_treated_as_a_completed_stop() {
        let err = anyhow::anyhow!(
            "Chromecast command failed: an internal error occurred, Invalid request (INVALID_MEDIA_SESSION_ID)."
        );
        assert!(is_stale_media_session(&err));
    }

    #[test]
    fn other_cast_errors_are_not_stale_sessions() {
        let err = anyhow::anyhow!("Chromecast command failed: connection reset");
        assert!(!is_stale_media_session(&err));
    }

    #[tokio::test]
    async fn stop_without_active_session_is_idempotent() {
        let state = ChromecastState {
            host: "127.0.0.1".to_string(),
            port: 1,
            app: Application {
                app_id: "CC1AD845".to_string(),
                session_id: "test-session".to_string(),
                transport_id: "test-transport".to_string(),
                namespaces: Vec::new(),
                display_name: "Default Media Receiver".to_string(),
                status_text: String::new(),
            },
            media_session_id: AtomicI32::new(-1),
            media: Mutex::new(Some(ChromecastMedia {
                content_id: "http://example.test/video.mp4".to_string(),
                title: "test".to_string(),
                content_type: "video/mp4".to_string(),
                duration_secs: Some(10.0),
                tracks: Vec::new(),
                active_track_ids: Vec::new(),
                remux: false,
            })),
            position_offset_secs: AtomicU64::new(0),
        };

        state.stop().await.unwrap();
        state.stop().await.unwrap();
        assert!(state.media().is_none());
        assert!(matches!(
            state.poll_status().await.unwrap(),
            ChromecastStatus::Ended(ChromecastEndReason::SessionGone)
        ));
    }

    fn status_entry(
        player_state: PlayerState,
        idle_reason: Option<IdleReason>,
        loading: bool,
    ) -> StatusEntry {
        StatusEntry {
            media_session_id: 1,
            media: None,
            playback_rate: 1.0,
            player_state,
            current_item_id: None,
            loading_item_id: None,
            preloaded_item_id: None,
            idle_reason,
            extended_status: loading.then_some(rust_cast::channels::media::ExtendedStatus {
                player_state: rust_cast::channels::media::ExtendedPlayerState::Loading,
                media_session_id: None,
                media: None,
            }),
            current_time: None,
            supported_media_commands: 0,
        }
    }

    #[test]
    fn idle_media_sessions_end_the_cast() {
        assert_eq!(
            idle_end_reason(&status_entry(
                PlayerState::Idle,
                Some(IdleReason::Cancelled),
                false
            )),
            Some(ChromecastEndReason::Idle(IdleReason::Cancelled))
        );
        assert_eq!(
            idle_end_reason(&status_entry(
                PlayerState::Idle,
                Some(IdleReason::Finished),
                false
            )),
            Some(ChromecastEndReason::Idle(IdleReason::Finished))
        );
        assert_eq!(
            idle_end_reason(&status_entry(PlayerState::Idle, None, false)),
            Some(ChromecastEndReason::Idle(IdleReason::Cancelled))
        );
    }

    #[test]
    fn active_or_loading_players_are_not_ended() {
        assert_eq!(
            idle_end_reason(&status_entry(PlayerState::Playing, None, false)),
            None
        );
        assert_eq!(
            idle_end_reason(&status_entry(PlayerState::Paused, None, false)),
            None
        );
        assert_eq!(
            idle_end_reason(&status_entry(
                PlayerState::Idle,
                Some(IdleReason::Cancelled),
                true
            )),
            None
        );
    }
}
