//! Keeps a secondary reader of a torrent file behind the video reader.
//!
//! Casting with embedded subtitles runs a second ffmpeg over the same file.
//! It decodes far faster than playback, so left alone it races ahead, and the
//! RAM pool then treats the pieces only IT has read as played-through and
//! evicts them before the video gets there. The follower therefore never
//! reads more than [`FOLLOW_AHEAD_BYTES`] past the leader.

use std::collections::HashMap;
use std::io;
use std::sync::Arc;

use axum::body::{Body, Bytes};
use futures_util::stream;
use parking_lot::Mutex;
use tokio::io::{AsyncRead, AsyncReadExt};
use tokio::sync::watch;

/// How far the follower may read past the leader. Enough for cues to arrive
/// before they are due, small next to the RAM buffer.
pub const FOLLOW_AHEAD_BYTES: u64 = 16 * 1024 * 1024;

/// The end of the file holds the seek index (MKV cues, MP4 moov). Reads there
/// are never held back, and never count as the video's position.
const INDEX_TAIL_BYTES: u64 = 8 * 1024 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Role {
    /// The video reader.
    Lead,
    /// A reader that must stay close to the video.
    Follow,
}

/// The video reader's position, per `(torrent, file)`.
#[derive(Debug, Default, Clone)]
pub struct Pacer {
    positions: Arc<Mutex<HashMap<(usize, usize), watch::Sender<u64>>>>,
}

impl Pacer {
    fn position(&self, key: (usize, usize)) -> watch::Sender<u64> {
        self.positions
            .lock()
            .entry(key)
            .or_insert_with(|| watch::Sender::new(0))
            .clone()
    }

    /// Forget a previous playback's position before a new one starts.
    pub fn reset(&self, key: (usize, usize)) {
        self.position(key).send_replace(0);
    }

    /// A response body that reads `reader`, which starts at `start` in a file
    /// of `file_len` bytes, and either reports or obeys the video position.
    pub fn body<R>(
        &self,
        key: (usize, usize),
        role: Role,
        reader: R,
        start: u64,
        file_len: u64,
        chunk: usize,
    ) -> Body
    where
        R: AsyncRead + Send + Unpin + 'static,
    {
        let position = self.position(key);
        let leader = position.subscribe();
        let state = (reader, start, position, leader);
        let tail = file_len.saturating_sub(INDEX_TAIL_BYTES);

        Body::from_stream(stream::try_unfold(
            state,
            move |(mut reader, mut pos, position, mut leader)| async move {
                if role == Role::Follow && pos < tail {
                    // The sender lives in this state, so this cannot fail.
                    leader
                        .wait_for(|video| pos < video.saturating_add(FOLLOW_AHEAD_BYTES))
                        .await
                        .map_err(io::Error::other)?;
                }
                let mut buf = vec![0u8; chunk];
                let read = reader.read(&mut buf).await?;
                if read == 0 {
                    return Ok::<_, io::Error>(None);
                }
                buf.truncate(read);
                pos += read as u64;
                if role == Role::Lead && pos <= tail {
                    position.send_replace(pos);
                }
                Ok(Some((Bytes::from(buf), (reader, pos, position, leader))))
            },
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use futures_util::StreamExt;
    use std::time::Duration;

    const MIB: u64 = 1024 * 1024;
    const LEN: u64 = 64 * MIB;
    const CHUNK: usize = MIB as usize;

    async fn take(body: &mut axum::body::BodyDataStream) -> Option<usize> {
        tokio::time::timeout(Duration::from_millis(100), body.next())
            .await
            .ok()
            .flatten()
            .map(|chunk| chunk.unwrap().len())
    }

    #[tokio::test]
    async fn follower_waits_for_the_video() {
        let pacer = Pacer::default();
        let reader = |len| tokio::io::repeat(0).take(len);
        let mut follow = pacer
            .body((1, 0), Role::Follow, reader(LEN), 0, LEN, CHUNK)
            .into_data_stream();
        let mut lead = pacer
            .body((1, 0), Role::Lead, reader(LEN), 0, LEN, CHUNK)
            .into_data_stream();

        for _ in 0..FOLLOW_AHEAD_BYTES / MIB {
            assert!(take(&mut follow).await.is_some());
        }
        assert!(take(&mut follow).await.is_none(), "ran past the window");

        assert!(take(&mut lead).await.is_some());
        assert!(take(&mut follow).await.is_some(), "did not resume");
    }

    #[tokio::test]
    async fn index_at_the_end_is_never_held_back() {
        let pacer = Pacer::default();
        let start = LEN - MIB;
        let mut follow = pacer
            .body(
                (1, 0),
                Role::Follow,
                tokio::io::repeat(0).take(MIB),
                start,
                LEN,
                CHUNK,
            )
            .into_data_stream();
        assert!(take(&mut follow).await.is_some());
    }
}
