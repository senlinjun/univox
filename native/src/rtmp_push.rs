//! Channel-bound RTMP 1.0 video publisher for Univox.
//!
//! Supports:
//! 1. Pure-Rust MP4 (ISO-BMFF with H.264/AVC video + optional AAC audio) and
//!    FLV streaming via `voxcore_rtmp::RtmpPublisher` — works on Android,
//!    Windows, and Linux without external binaries.
//! 2. Desktop `ffmpeg` transcode fallback when a user picks another format
//!    (e.g. MKV, WebM, MOV/HEVC) and `ffmpeg` is available on `PATH`.
//! 3. External encoder tracking (OBS / FFmpeg via generated RTMP URL + key).

use crate::{fmp4, RUNTIME, TsEvent, TsRtmpPushStatus, TsRtmpTicket};

use bytes::Bytes;
use once_cell::sync::Lazy;
use parking_lot::Mutex;
use reqwest::Client;
use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::sync::{mpsc, oneshot, watch};
use voxcore_rtmp::{Amf0Value, RtmpPublisher};

static ACTIVE_PUSH_CANCEL: Lazy<Mutex<Option<watch::Sender<bool>>>> =
    Lazy::new(|| Mutex::new(None));
static PUSH_STATUS: Lazy<Mutex<TsRtmpPushStatus>> =
    Lazy::new(|| Mutex::new(TsRtmpPushStatus::default()));
static ACTIVE_URL_QUEUE_TX: Lazy<Mutex<Option<(u32, mpsc::UnboundedSender<UrlQueueCmd>)>>> =
    Lazy::new(|| Mutex::new(None));

#[derive(Debug, Clone, serde::Deserialize)]
pub struct UrlSourceSpec {
    pub item_id: String,
    #[serde(default)]
    pub title: String,
    pub video_urls: Vec<String>,
    #[serde(default)]
    pub audio_urls: Vec<String>,
    #[serde(default)]
    pub headers: HashMap<String, String>,
    #[serde(default)]
    pub duration_ms: u64,
}

pub(crate) enum UrlQueueCmd {
    Switch(UrlSourceSpec),
    Finish,
}

/// Switches the currently running URL RTMP push session to a new media item
/// without tearing down the RTMP publish connection.
pub fn switch_url_source(cid: u32, spec: UrlSourceSpec) -> bool {
    let guard = ACTIVE_URL_QUEUE_TX.lock();
    let Some((active_cid, ref tx)) = *guard else {
        return false;
    };
    if cid != 0 && active_cid != cid {
        return false;
    }
    tx.send(UrlQueueCmd::Switch(spec)).is_ok()
}

/// Returns a snapshot of the active (or last) RTMP push status.
pub fn current_status() -> TsRtmpPushStatus {
    PUSH_STATUS.lock().clone()
}

fn update_status(f: impl FnOnce(&mut TsRtmpPushStatus)) {
    let snapshot = {
        let mut st = PUSH_STATUS.lock();
        f(&mut st);
        st.clone()
    };
    crate::emit_event(TsEvent::RtmpPushState { status: snapshot });
}

/// Records an external-encoder reservation (OBS / FFmpeg) awaiting connection.
pub fn set_external_status(ticket: &TsRtmpTicket) {
    cancel_active("replaced");
    let expires_at_ms = if ticket.expires_in_secs > 0 {
        let now_ms = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis() as u64;
        now_ms.saturating_add(ticket.expires_in_secs.saturating_mul(1000))
    } else {
        0
    };
    update_status(|st| {
        *st = TsRtmpPushStatus {
            active: true,
            channel_id: ticket.channel_id,
            stream_id: ticket.stream_id.clone(),
            title: ticket.title.clone().unwrap_or_default(),
            file_path: String::new(),
            file_name: String::new(),
            rtmp_url: ticket.rtmp_url.clone(),
            app: ticket.app.clone(),
            stream_key: ticket.stream_key.clone(),
            has_password: ticket.has_password,
            mode: "external".into(),
            backend: "external".into(),
            elapsed_ms: 0,
            duration_ms: 0,
            loop_video: false,
            state: "waiting".into(),
            error: None,
            expires_at_ms,
            item_id: String::new(),
        };
    });
}

/// Marks a waiting external push as live when the server announces `RtmpStreamStarted`.
pub fn mark_live_if_matching(stream_id: &str) {
    let mut changed = None;
    {
        let mut st = PUSH_STATUS.lock();
        if st.active && st.stream_id == stream_id && st.state != "live" {
            st.state = "live".into();
            st.expires_at_ms = 0;
            changed = Some(st.clone());
        }
    }
    if let Some(status) = changed {
        crate::emit_event(TsEvent::RtmpPushState { status });
    }
}

/// Cancels any active local push (and clears external waiting state).
pub fn cancel_active(reason: &str) {
    if let Some((_, qtx)) = ACTIVE_URL_QUEUE_TX.lock().take() {
        let _ = qtx.send(UrlQueueCmd::Finish);
    }
    if let Some(tx) = ACTIVE_PUSH_CANCEL.lock().take() {
        let _ = tx.send(true);
    }
    let mut changed = None;
    {
        let mut st = PUSH_STATUS.lock();
        if st.active {
            st.active = false;
            st.state = "stopped".into();
            if reason != "stopped" && reason != "finished" && reason != "replaced" && !reason.is_empty()
            {
                st.error = Some(reason.to_string());
            }
            changed = Some(st.clone());
        }
    }
    if let Some(status) = changed {
        crate::emit_event(TsEvent::RtmpPushState { status });
    }
}

/// Cancels local push only if it belongs to `cid` or `stream_id`.
pub fn cancel_if_matches(cid: u32, stream_id: &str, reason: &str) {
    let matches = {
        let st = PUSH_STATUS.lock();
        st.active && (st.channel_id == cid || (!stream_id.is_empty() && st.stream_id == stream_id))
    };
    if matches {
        cancel_active(reason);
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ContainerKind {
    Flv,
    Mp4,
    Other,
}

fn sniff_container(path: &Path) -> Result<ContainerKind, String> {
    let mut f = File::open(path).map_err(|e| format!("Cannot open video file: {e}"))?;
    let mut head = [0u8; 12];
    let n = f
        .read(&mut head)
        .map_err(|e| format!("Cannot read video file: {e}"))?;
    if n >= 4 && &head[..4] == b"FLV\x01" {
        return Ok(ContainerKind::Flv);
    }
    if n >= 8 && &head[4..8] == b"ftyp" {
        return Ok(ContainerKind::Mp4);
    }
    Ok(ContainerKind::Other)
}

fn format_rtmp_addr(host: &str, port: u16) -> String {
    let trimmed = host.trim();
    if trimmed.contains(':') && !trimmed.starts_with('[') {
        format!("[{trimmed}]:{port}")
    } else {
        format!("{trimmed}:{port}")
    }
}

/// Starts pushing a local video file to the reserved RTMP ticket.
pub fn start_file_push(
    ticket: TsRtmpTicket,
    file_path: String,
    loop_video: bool,
    on_stopped: Arc<dyn Fn() + Send + Sync>,
) {
    cancel_active("replaced");
    let (cancel_tx, cancel_rx) = watch::channel(false);
    *ACTIVE_PUSH_CANCEL.lock() = Some(cancel_tx);

    let file_name = Path::new(&file_path)
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("video")
        .to_string();

    update_status(|st| {
        *st = TsRtmpPushStatus {
            active: true,
            channel_id: ticket.channel_id,
            stream_id: ticket.stream_id.clone(),
            title: ticket.title.clone().unwrap_or_default(),
            file_path: file_path.clone(),
            file_name,
            rtmp_url: ticket.rtmp_url.clone(),
            app: ticket.app.clone(),
            stream_key: ticket.stream_key.clone(),
            has_password: ticket.has_password,
            mode: "file".into(),
            backend: "native".into(),
            elapsed_ms: 0,
            duration_ms: 0,
            loop_video,
            state: "connecting".into(),
            error: None,
            expires_at_ms: 0,
            item_id: String::new(),
        };
    });

    RUNTIME.spawn(async move {
        let stream_id = ticket.stream_id.clone();
        let res = run_file_push(&ticket, &file_path, loop_video, cancel_rx).await;

        // Clean up active cancel sender if it's still ours.
        let is_current = PUSH_STATUS.lock().stream_id == stream_id;
        let cancelled = match &res {
            Ok(()) => false,
            Err(e) if e == "cancelled" => true,
            Err(_) => false,
        };

        if is_current {
            ACTIVE_PUSH_CANCEL.lock().take();
            update_status(|st| {
                if st.stream_id == stream_id {
                    st.active = false;
                    match &res {
                        Ok(()) => {
                            st.state = "finished".into();
                            st.error = None;
                        }
                        Err(e) if e == "cancelled" => {
                            st.state = "stopped".into();
                            st.error = None;
                        }
                        Err(e) => {
                            st.state = "error".into();
                            st.error = Some(e.clone());
                        }
                    }
                }
            });
        }

        if !cancelled {
            on_stopped();
        }
    });
}

async fn run_file_push(
    ticket: &TsRtmpTicket,
    file_path: &str,
    loop_video: bool,
    cancel_rx: watch::Receiver<bool>,
) -> Result<(), String> {
    let path = Path::new(file_path);
    let kind = sniff_container(path)?;

    match kind {
        ContainerKind::Flv => stream_flv_file(ticket, path, loop_video, cancel_rx).await,
        ContainerKind::Mp4 => match parse_mp4_file(path) {
            Ok(parsed) => stream_mp4_file(ticket, path, parsed, loop_video, cancel_rx).await,
            Err(native_err) => {
                #[cfg(not(target_os = "android"))]
                {
                    if ffmpeg_available().await {
                        return stream_via_ffmpeg(ticket, path, loop_video, cancel_rx).await;
                    }
                }
                Err(native_err)
            }
        },
        ContainerKind::Other => {
            #[cfg(not(target_os = "android"))]
            {
                if ffmpeg_available().await {
                    return stream_via_ffmpeg(ticket, path, loop_video, cancel_rx).await;
                }
                return Err(
                    "Unsupported container format for native pusher (supports H.264 MP4 / FLV), and ffmpeg was not found on PATH"
                        .into(),
                );
            }
            #[cfg(target_os = "android")]
            {
                Err("Only H.264 MP4 and FLV video files are supported on Android".into())
            }
        }
    }
}

#[cfg(not(target_os = "android"))]
async fn ffmpeg_available() -> bool {
    tokio::process::Command::new("ffmpeg")
        .arg("-version")
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .await
        .map(|s| s.success())
        .unwrap_or(false)
}

#[cfg(not(target_os = "android"))]
async fn stream_via_ffmpeg(
    ticket: &TsRtmpTicket,
    path: &Path,
    loop_video: bool,
    mut cancel_rx: watch::Receiver<bool>,
) -> Result<(), String> {
    let stream_id = ticket.stream_id.clone();
    update_status(|st| {
        if st.stream_id == stream_id {
            st.backend = "ffmpeg".into();
            st.state = "live".into();
        }
    });

    let mut cmd = tokio::process::Command::new("ffmpeg");
    cmd.arg("-hide_banner")
        .arg("-loglevel")
        .arg("error")
        .arg("-re");
    if loop_video {
        cmd.arg("-stream_loop").arg("-1");
    }
    cmd.arg("-i")
        .arg(path)
        .arg("-c:v")
        .arg("libx264")
        .arg("-preset")
        .arg("veryfast")
        .arg("-tune")
        .arg("zerolatency")
        .arg("-pix_fmt")
        .arg("yuv420p")
        .arg("-g")
        .arg("60")
        .arg("-c:a")
        .arg("aac")
        .arg("-ar")
        .arg("44100")
        .arg("-b:a")
        .arg("128k")
        .arg("-f")
        .arg("flv")
        .arg(&ticket.rtmp_url)
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true);

    let mut child = cmd
        .spawn()
        .map_err(|e| format!("Failed to start ffmpeg: {e}"))?;
    let mut stderr = child.stderr.take();
    let started = Instant::now();
    let mut ticker = tokio::time::interval(Duration::from_secs(1));
    ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);

    loop {
        if *cancel_rx.borrow() {
            let _ = child.kill().await;
            return Err("cancelled".into());
        }
        tokio::select! {
            _ = cancel_rx.changed() => {
                if *cancel_rx.borrow() {
                    let _ = child.kill().await;
                    return Err("cancelled".into());
                }
            }
            _ = ticker.tick() => {
                let elapsed = started.elapsed().as_millis() as u64;
                update_status(|st| {
                    if st.stream_id == stream_id {
                        st.elapsed_ms = elapsed;
                    }
                });
            }
            status = child.wait() => {
                let exit = status.map_err(|e| format!("ffmpeg wait failed: {e}"))?;
                if exit.success() {
                    return Ok(());
                }
                let mut err_buf = String::new();
                if let Some(mut se) = stderr.take() {
                    use tokio::io::AsyncReadExt;
                    let _ = se.read_to_string(&mut err_buf).await;
                }
                let msg = err_buf.trim();
                return Err(if msg.is_empty() {
                    format!("ffmpeg exited with {exit}")
                } else {
                    format!("ffmpeg error: {msg}")
                });
            }
        }
    }
}

// ─── FLV Streaming ──────────────────────────────────────────────────────────

struct FlvTagMeta {
    tag_type: u8,
    timestamp: u32,
    offset: u64,
    size: u32,
}

fn parse_flv_tags(path: &Path) -> Result<(Vec<FlvTagMeta>, u64), String> {
    let mut f = File::open(path).map_err(|e| format!("open flv: {e}"))?;
    let mut header = [0u8; 9];
    f.read_exact(&mut header)
        .map_err(|e| format!("read flv header: {e}"))?;
    if &header[..3] != b"FLV" {
        return Err("Not a valid FLV file".into());
    }
    let data_offset = u32::from_be_bytes([header[5], header[6], header[7], header[8]]) as u64;
    f.seek(SeekFrom::Start(data_offset + 4))
        .map_err(|e| format!("seek flv body: {e}"))?;

    let mut tags = Vec::new();
    let mut max_ts = 0u64;
    let mut tag_hdr = [0u8; 11];
    loop {
        match f.read_exact(&mut tag_hdr) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => break,
            Err(e) => return Err(format!("read flv tag: {e}")),
        }
        let tag_type = tag_hdr[0] & 0x1F;
        let data_size = u32::from_be_bytes([0, tag_hdr[1], tag_hdr[2], tag_hdr[3]]);
        let ts_low = u32::from_be_bytes([0, tag_hdr[4], tag_hdr[5], tag_hdr[6]]);
        let ts_ext = (tag_hdr[7] as u32) << 24;
        let timestamp = ts_ext | ts_low;
        let payload_offset = f
            .stream_position()
            .map_err(|e| format!("flv pos: {e}"))?;
        if f.seek(SeekFrom::Current(data_size as i64 + 4)).is_err() {
            break;
        }
        if matches!(tag_type, 8 | 9 | 18) {
            max_ts = max_ts.max(timestamp as u64);
            tags.push(FlvTagMeta {
                tag_type,
                timestamp,
                offset: payload_offset,
                size: data_size,
            });
        }
    }
    if tags.is_empty() {
        return Err("FLV file contains no media tags".into());
    }
    Ok((tags, max_ts))
}

async fn stream_flv_file(
    ticket: &TsRtmpTicket,
    path: &Path,
    loop_video: bool,
    mut cancel_rx: watch::Receiver<bool>,
) -> Result<(), String> {
    let (tags, duration_ms) = parse_flv_tags(path)?;
    let addr = format_rtmp_addr(&ticket.rtmp_host, ticket.rtmp_port);
    let mut publisher = RtmpPublisher::connect(&addr, &ticket.app, &ticket.stream_key)
        .await
        .map_err(|e| format!("RTMP connect failed: {e}"))?;

    let stream_id = ticket.stream_id.clone();
    update_status(|st| {
        if st.stream_id == stream_id {
            st.backend = "native_flv".into();
            st.duration_ms = duration_ms;
            st.state = "live".into();
        }
    });

    let mut file = File::open(path).map_err(|e| format!("open flv: {e}"))?;
    let mut buf = Vec::new();
    let start_instant = Instant::now();
    let mut ts_base_ms = 0u64;
    let mut last_progress = Instant::now();

    'outer: loop {
        let mut max_loop_ts = 0u64;
        for tag in &tags {
            if *cancel_rx.borrow() {
                let _ = publisher.close().await;
                return Err("cancelled".into());
            }
            let target_ms = ts_base_ms + tag.timestamp as u64;
            max_loop_ts = max_loop_ts.max(tag.timestamp as u64);
            if !pace_wait(start_instant, target_ms, &mut cancel_rx).await {
                let _ = publisher.close().await;
                return Err("cancelled".into());
            }

            file.seek(SeekFrom::Start(tag.offset))
                .map_err(|e| format!("seek flv payload: {e}"))?;
            buf.resize(tag.size as usize, 0);
            file.read_exact(&mut buf)
                .map_err(|e| format!("read flv payload: {e}"))?;

            let ts_u32 = target_ms as u32;
            let payload = Bytes::copy_from_slice(&buf);
            let send_res = match tag.tag_type {
                8 => publisher.send_audio(ts_u32, payload).await,
                9 => publisher.send_video(ts_u32, payload).await,
                18 => {
                    // Forward metadata frame directly as AMF0 data payload if needed;
                    // extract onMetaData properties or pass raw if already formatted.
                    if let Ok(vals) = voxcore_rtmp::amf0::decode_values(&payload) {
                        if let Some(Amf0Value::EcmaArray(props)) =
                            vals.iter().find(|v| matches!(v, Amf0Value::EcmaArray(_)))
                        {
                            // Live broadcasts should not advertise a fixed VOD duration.
                            let filtered: Vec<(String, Amf0Value)> = props
                                .iter()
                                .filter(|(k, _)| !k.eq_ignore_ascii_case("duration"))
                                .cloned()
                                .collect();
                            publisher.send_metadata(filtered).await
                        } else {
                            Ok(())
                        }
                    } else {
                        Ok(())
                    }
                }
                _ => Ok(()),
            };
            if let Err(e) = send_res {
                let _ = publisher.close().await;
                return Err(format!("RTMP send failed: {e}"));
            }

            if last_progress.elapsed() >= Duration::from_millis(500) {
                last_progress = Instant::now();
                let pos_ms = tag.timestamp as u64;
                update_status(|st| {
                    if st.stream_id == stream_id {
                        st.elapsed_ms = pos_ms;
                    }
                });
            }
        }
        if !loop_video {
            break 'outer;
        }
        ts_base_ms += max_loop_ts.max(100);
    }

    let _ = publisher.close().await;
    Ok(())
}

// ─── Pure-Rust MP4 (ISO-BMFF) Demuxer & RTMP Streamer ──────────────────────

#[derive(Debug, Clone)]
pub(crate) struct Mp4Sample {
    pub is_video: bool,
    pub is_keyframe: bool,
    pub dts_ms: u64,
    pub cts_ms: i32,
    pub offset: u64,
    pub size: u32,
}

#[derive(Debug, Clone)]
pub(crate) struct ParsedMp4 {
    pub width: u32,
    pub height: u32,
    pub duration_ms: u64,
    pub video_seq_header: Vec<u8>,
    pub audio_seq_header: Option<Vec<u8>>,
    pub samples: Vec<Mp4Sample>,
}

#[derive(Default)]
pub(crate) struct RawTrack {
    pub(crate) kind: Option<[u8; 4]>, // b"vide" or b"soun"
    pub(crate) timescale: u32,
    pub(crate) duration: u64,
    pub(crate) width: u32,
    pub(crate) height: u32,
    pub(crate) avcc: Option<Vec<u8>>,
    pub(crate) aac_config: Option<Vec<u8>>,
    stts: Vec<(u32, u32)>,     // (sample_count, sample_delta)
    ctts: Vec<(u32, i32)>,     // (sample_count, sample_offset)
    stss: HashSet<u32>,        // 1-based sync sample numbers
    has_stss: bool,
    stsc: Vec<(u32, u32, u32)>, // (first_chunk, samples_per_chunk, desc_idx)
    fixed_sample_size: u32,
    sample_sizes: Vec<u32>,
    sample_count: u32,
    chunk_offsets: Vec<u64>,
}

pub(crate) fn read_u16_be(b: &[u8]) -> Result<u16, String> {
    b.get(0..2)
        .and_then(|s| s.try_into().ok())
        .map(u16::from_be_bytes)
        .ok_or_else(|| "unexpected EOF reading u16".into())
}

pub(crate) fn read_u32_be(b: &[u8]) -> Result<u32, String> {
    b.get(0..4)
        .and_then(|s| s.try_into().ok())
        .map(u32::from_be_bytes)
        .ok_or_else(|| "unexpected EOF reading u32".into())
}

pub(crate) fn read_u64_be(b: &[u8]) -> Result<u64, String> {
    b.get(0..8)
        .and_then(|s| s.try_into().ok())
        .map(u64::from_be_bytes)
        .ok_or_else(|| "unexpected EOF reading u64".into())
}

pub(crate) fn parse_mp4_file(path: &Path) -> Result<ParsedMp4, String> {
    let mut f = File::open(path).map_err(|e| format!("open mp4: {e}"))?;
    let file_len = f
        .metadata()
        .map_err(|e| format!("stat mp4: {e}"))?
        .len();

    let mut moov_data: Option<Vec<u8>> = None;
    let mut pos = 0u64;
    while pos + 8 <= file_len {
        f.seek(SeekFrom::Start(pos))
            .map_err(|e| format!("seek mp4 box: {e}"))?;
        let mut hdr = [0u8; 8];
        if f.read_exact(&mut hdr).is_err() {
            break;
        }
        let size32 = u32::from_be_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]) as u64;
        let box_type = &hdr[4..8];
        let (header_len, box_size) = if size32 == 1 {
            let mut ext = [0u8; 8];
            f.read_exact(&mut ext)
                .map_err(|e| format!("read mp4 largesize: {e}"))?;
            (16u64, u64::from_be_bytes(ext))
        } else if size32 == 0 {
            (8u64, file_len - pos)
        } else {
            (8u64, size32)
        };
        if box_size < header_len || pos + box_size > file_len {
            break;
        }
        if box_type == b"moov" {
            let payload_len = (box_size - header_len) as usize;
            if payload_len > 64 * 1024 * 1024 {
                return Err("MP4 moov box exceeds 64 MiB limit".into());
            }
            let mut buf = vec![0u8; payload_len];
            f.read_exact(&mut buf)
                .map_err(|e| format!("read moov: {e}"))?;
            moov_data = Some(buf);
            break;
        }
        pos += box_size;
    }

    let moov = moov_data.ok_or_else(|| "MP4 file has no moov box".to_string())?;
    let mut tracks = Vec::new();
    iter_boxes(&moov, |kind, body| {
        if &kind == b"trak" {
            let mut trk = RawTrack::default();
            parse_trak(body, &mut trk)?;
            tracks.push(trk);
        }
        Ok(())
    })?;

    let video_track = tracks
        .iter()
        .find(|t| t.kind == Some(*b"vide") && t.avcc.is_some())
        .ok_or_else(|| {
            "No H.264/AVC video track found in MP4 (HEVC/AV1/VP9 require ffmpeg fallback)".to_string()
        })?;

    let avcc = video_track.avcc.as_ref().unwrap();
    let mut video_seq_header = Vec::with_capacity(5 + avcc.len());
    video_seq_header.extend_from_slice(&[0x17, 0x00, 0x00, 0x00, 0x00]);
    video_seq_header.extend_from_slice(avcc);

    let audio_track = tracks
        .iter()
        .find(|t| t.kind == Some(*b"soun") && t.aac_config.is_some());
    let audio_seq_header = audio_track.map(|at| {
        let asc = at.aac_config.as_ref().unwrap();
        let mut hdr = Vec::with_capacity(2 + asc.len());
        hdr.extend_from_slice(&[0xAF, 0x00]);
        hdr.extend_from_slice(asc);
        hdr
    });

    let mut samples = build_track_samples(video_track, true)?;
    let video_dur_ms = if video_track.timescale > 0 {
        video_track.duration.saturating_mul(1000) / video_track.timescale as u64
    } else {
        0
    };
    let mut max_dts_ms = samples.iter().map(|s| s.dts_ms).max().unwrap_or(0);

    if let Some(at) = audio_track {
        if let Ok(mut audio_samples) = build_track_samples(at, false) {
            max_dts_ms = max_dts_ms.max(audio_samples.iter().map(|s| s.dts_ms).max().unwrap_or(0));
            samples.append(&mut audio_samples);
        }
    }

    samples.sort_by_key(|s| (s.dts_ms, !s.is_video));

    Ok(ParsedMp4 {
        width: video_track.width,
        height: video_track.height,
        duration_ms: video_dur_ms.max(max_dts_ms),
        video_seq_header,
        audio_seq_header,
        samples,
    })
}

pub(crate) fn iter_boxes(data: &[u8], mut cb: impl FnMut([u8; 4], &[u8]) -> Result<(), String>) -> Result<(), String> {
    let mut pos = 0usize;
    while pos + 8 <= data.len() {
        let size32 = u32::from_be_bytes([data[pos], data[pos + 1], data[pos + 2], data[pos + 3]]) as usize;
        let kind: [u8; 4] = data[pos + 4..pos + 8].try_into().unwrap();
        let (hdr_len, box_size) = if size32 == 1 {
            if pos + 16 > data.len() {
                break;
            }
            let s64 = u64::from_be_bytes(data[pos + 8..pos + 16].try_into().unwrap()) as usize;
            (16, s64)
        } else if size32 == 0 {
            (8, data.len() - pos)
        } else {
            (8, size32)
        };
        if box_size < hdr_len || pos + box_size > data.len() {
            break;
        }
        cb(kind, &data[pos + hdr_len..pos + box_size])?;
        pos += box_size;
    }
    Ok(())
}

fn parse_trak(data: &[u8], trk: &mut RawTrack) -> Result<(), String> {
    iter_boxes(data, |kind, body| {
        if &kind == b"mdia" {
            parse_mdia(body, trk)?;
        }
        Ok(())
    })
}

fn parse_mdia(data: &[u8], trk: &mut RawTrack) -> Result<(), String> {
    iter_boxes(data, |kind, body| {
        match &kind {
            b"mdhd" => {
                if body.len() >= 24 {
                    let version = body[0];
                    if version == 0 && body.len() >= 20 {
                        trk.timescale = read_u32_be(&body[12..16])?;
                        trk.duration = read_u32_be(&body[16..20])? as u64;
                    } else if version == 1 && body.len() >= 32 {
                        trk.timescale = read_u32_be(&body[20..24])?;
                        trk.duration = read_u64_be(&body[24..32])?;
                    }
                }
            }
            b"hdlr" => {
                if body.len() >= 12 {
                    trk.kind = Some(body[8..12].try_into().unwrap());
                }
            }
            b"minf" => {
                iter_boxes(body, |k2, b2| {
                    if &k2 == b"stbl" {
                        parse_stbl(b2, trk)?;
                    }
                    Ok(())
                })?;
            }
            _ => {}
        }
        Ok(())
    })
}

fn parse_stbl(data: &[u8], trk: &mut RawTrack) -> Result<(), String> {
    iter_boxes(data, |kind, body| {
        match &kind {
            b"stsd" => parse_stsd(body, trk)?,
            b"stts" => {
                if body.len() >= 8 {
                    let count = read_u32_be(&body[4..8])? as usize;
                    for i in 0..count {
                        let off = 8 + i * 8;
                        if off + 8 > body.len() {
                            break;
                        }
                        trk.stts
                            .push((read_u32_be(&body[off..off + 4])?, read_u32_be(&body[off + 4..off + 8])?));
                    }
                }
            }
            b"ctts" => {
                if body.len() >= 8 {
                    let version = body[0];
                    let count = read_u32_be(&body[4..8])? as usize;
                    for i in 0..count {
                        let off = 8 + i * 8;
                        if off + 8 > body.len() {
                            break;
                        }
                        let sc = read_u32_be(&body[off..off + 4])?;
                        let val = if version == 0 {
                            read_u32_be(&body[off + 4..off + 8])? as i32
                        } else {
                            read_u32_be(&body[off + 4..off + 8])? as i32
                        };
                        trk.ctts.push((sc, val));
                    }
                }
            }
            b"stss" => {
                trk.has_stss = true;
                if body.len() >= 8 {
                    let count = read_u32_be(&body[4..8])? as usize;
                    for i in 0..count {
                        let off = 8 + i * 4;
                        if off + 4 > body.len() {
                            break;
                        }
                        trk.stss.insert(read_u32_be(&body[off..off + 4])?);
                    }
                }
            }
            b"stsc" => {
                if body.len() >= 8 {
                    let count = read_u32_be(&body[4..8])? as usize;
                    for i in 0..count {
                        let off = 8 + i * 12;
                        if off + 12 > body.len() {
                            break;
                        }
                        trk.stsc.push((
                            read_u32_be(&body[off..off + 4])?,
                            read_u32_be(&body[off + 4..off + 8])?,
                            read_u32_be(&body[off + 8..off + 12])?,
                        ));
                    }
                }
            }
            b"stsz" => {
                if body.len() >= 12 {
                    trk.fixed_sample_size = read_u32_be(&body[4..8])?;
                    trk.sample_count = read_u32_be(&body[8..12])?;
                    if trk.fixed_sample_size == 0 {
                        let count = trk.sample_count as usize;
                        trk.sample_sizes.reserve(count.min(65536));
                        for i in 0..count {
                            let off = 12 + i * 4;
                            if off + 4 > body.len() {
                                break;
                            }
                            trk.sample_sizes.push(read_u32_be(&body[off..off + 4])?);
                        }
                    }
                }
            }
            b"stco" => {
                if body.len() >= 8 {
                    let count = read_u32_be(&body[4..8])? as usize;
                    for i in 0..count {
                        let off = 8 + i * 4;
                        if off + 4 > body.len() {
                            break;
                        }
                        trk.chunk_offsets.push(read_u32_be(&body[off..off + 4])? as u64);
                    }
                }
            }
            b"co64" => {
                if body.len() >= 8 {
                    let count = read_u32_be(&body[4..8])? as usize;
                    for i in 0..count {
                        let off = 8 + i * 8;
                        if off + 8 > body.len() {
                            break;
                        }
                        trk.chunk_offsets.push(read_u64_be(&body[off..off + 8])?);
                    }
                }
            }
            _ => {}
        }
        Ok(())
    })
}

pub(crate) fn parse_stsd(body: &[u8], trk: &mut RawTrack) -> Result<(), String> {
    if body.len() < 8 {
        return Ok(());
    }
    iter_boxes(&body[8..], |kind, entry| {
        if &kind == b"avc1" || &kind == b"avc3" {
            // VideoSampleEntry fixed header is 78 bytes after box header.
            if entry.len() >= 78 {
                trk.width = read_u16_be(&entry[24..26])? as u32;
                trk.height = read_u16_be(&entry[26..28])? as u32;
                iter_boxes(&entry[78..], |k2, b2| {
                    if &k2 == b"avcC" && !b2.is_empty() {
                        trk.avcc = Some(b2.to_vec());
                    }
                    Ok(())
                })?;
            }
        } else if &kind == b"mp4a" && entry.len() >= 28 {
            let version = read_u16_be(&entry[8..10]).unwrap_or(0);
            let skip = match version {
                0 => 28,
                1 => 44,
                2 => 64,
                _ => 28,
            };
            if entry.len() > skip {
                iter_boxes(&entry[skip..], |k2, b2| {
                    if &k2 == b"esds" {
                        if let Some(asc) = parse_esds_asc(b2) {
                            trk.aac_config = Some(asc);
                        }
                    } else if &k2 == b"wave" {
                        let _ = iter_boxes(b2, |k3, b3| {
                            if &k3 == b"esds" {
                                if let Some(asc) = parse_esds_asc(b3) {
                                    trk.aac_config = Some(asc);
                                }
                            }
                            Ok(())
                        });
                    }
                    Ok(())
                })?;
            }
        }
        Ok(())
    })
}

fn read_mp4_descr_len(data: &[u8], idx: &mut usize) -> Option<usize> {
    let mut len = 0usize;
    for _ in 0..4 {
        let b = *data.get(*idx)?;
        *idx += 1;
        len = (len << 7) | (b & 0x7F) as usize;
        if (b & 0x80) == 0 {
            return Some(len);
        }
    }
    Some(len)
}

pub(crate) fn parse_esds_asc(body: &[u8]) -> Option<Vec<u8>> {
    if body.len() < 8 {
        return None;
    }
    let mut i = 4; // skip version+flags
    while i < body.len() {
        let tag = *body.get(i)?;
        i += 1;
        let len = read_mp4_descr_len(body, &mut i)?;
        let end = i.saturating_add(len).min(body.len());
        match tag {
            0x03 => {
                // ES_Descriptor: 2B ES_ID + 1B flags
                if i + 3 > end {
                    return None;
                }
                let flags = body[i + 2];
                i += 3;
                if (flags & 0x80) != 0 {
                    i += 2;
                }
                if (flags & 0x40) != 0 {
                    let url_len = *body.get(i)? as usize;
                    i += 1 + url_len;
                }
                if (flags & 0x20) != 0 {
                    i += 2;
                }
            }
            0x04 => {
                // DecoderConfigDescriptor: 13B header, then nested DecoderSpecificInfo (0x05)
                if i + 13 > end {
                    return None;
                }
                i += 13;
            }
            0x05 => {
                return Some(body[i..end].to_vec());
            }
            _ => {
                i = end;
            }
        }
    }
    None
}

fn build_track_samples(trk: &RawTrack, is_video: bool) -> Result<Vec<Mp4Sample>, String> {
    let timescale = trk.timescale.max(1) as u64;
    let total_samples = if trk.fixed_sample_size > 0 {
        trk.sample_count as usize
    } else {
        trk.sample_sizes.len()
    };
    if total_samples == 0 || trk.chunk_offsets.is_empty() || trk.stsc.is_empty() {
        return Err("MP4 track has incomplete sample tables".into());
    }

    // Build per-sample DTS from stts.
    let mut dts_ticks = Vec::with_capacity(total_samples);
    let mut cur_dts = 0u64;
    for &(cnt, delta) in &trk.stts {
        for _ in 0..cnt {
            if dts_ticks.len() >= total_samples {
                break;
            }
            dts_ticks.push(cur_dts);
            cur_dts = cur_dts.saturating_add(delta as u64);
        }
    }
    while dts_ticks.len() < total_samples {
        dts_ticks.push(cur_dts);
    }

    // Build per-sample CTS offset from ctts (optional).
    let mut cts_ticks = Vec::with_capacity(total_samples);
    for &(cnt, off) in &trk.ctts {
        for _ in 0..cnt {
            if cts_ticks.len() >= total_samples {
                break;
            }
            cts_ticks.push(off);
        }
    }
    while cts_ticks.len() < total_samples {
        cts_ticks.push(0);
    }

    // Expand stsc + stco + stsz into byte offsets.
    let mut samples = Vec::with_capacity(total_samples);
    let mut sample_idx = 0usize;
    let num_chunks = trk.chunk_offsets.len();

    for (stsc_i, &(first_chunk, samples_per_chunk, _)) in trk.stsc.iter().enumerate() {
        let start_chunk = (first_chunk.max(1) - 1) as usize;
        let next_chunk = trk
            .stsc
            .get(stsc_i + 1)
            .map(|e| (e.0.max(1) - 1) as usize)
            .unwrap_or(num_chunks)
            .min(num_chunks);
        for chunk_idx in start_chunk..next_chunk {
            let mut offset = trk.chunk_offsets[chunk_idx];
            for _ in 0..samples_per_chunk {
                if sample_idx >= total_samples {
                    break;
                }
                let size = if trk.fixed_sample_size > 0 {
                    trk.fixed_sample_size
                } else {
                    trk.sample_sizes[sample_idx]
                };
                let dts_ms = dts_ticks[sample_idx].saturating_mul(1000) / timescale;
                let cts_ms = ((cts_ticks[sample_idx] as i64) * 1000 / timescale as i64) as i32;
                let is_keyframe = if !is_video || !trk.has_stss {
                    true
                } else {
                    trk.stss.contains(&((sample_idx + 1) as u32))
                };
                samples.push(Mp4Sample {
                    is_video,
                    is_keyframe,
                    dts_ms,
                    cts_ms,
                    offset,
                    size,
                });
                offset = offset.saturating_add(size as u64);
                sample_idx += 1;
            }
        }
    }

    Ok(samples)
}

pub(crate) async fn stream_mp4_file(
    ticket: &TsRtmpTicket,
    path: &Path,
    parsed: ParsedMp4,
    loop_video: bool,
    mut cancel_rx: watch::Receiver<bool>,
) -> Result<(), String> {
    let addr = format_rtmp_addr(&ticket.rtmp_host, ticket.rtmp_port);
    let mut publisher = RtmpPublisher::connect(&addr, &ticket.app, &ticket.stream_key)
        .await
        .map_err(|e| format!("RTMP connect failed: {e}"))?;

    let stream_id = ticket.stream_id.clone();
    update_status(|st| {
        if st.stream_id == stream_id {
            st.backend = "native_mp4".into();
            st.duration_ms = parsed.duration_ms;
            st.state = "live".into();
        }
    });

    let mut meta_props = vec![
        ("width".into(), Amf0Value::Number(parsed.width as f64)),
        ("height".into(), Amf0Value::Number(parsed.height as f64)),
        ("videocodecid".into(), Amf0Value::Number(7.0)),
    ];
    if parsed.audio_seq_header.is_some() {
        meta_props.push(("audiocodecid".into(), Amf0Value::Number(10.0)));
    }
    publisher
        .send_metadata(meta_props)
        .await
        .map_err(|e| format!("RTMP metadata failed: {e}"))?;
    publisher
        .send_video(0, parsed.video_seq_header.clone())
        .await
        .map_err(|e| format!("RTMP video seq header failed: {e}"))?;
    if let Some(ref aseq) = parsed.audio_seq_header {
        publisher
            .send_audio(0, aseq.clone())
            .await
            .map_err(|e| format!("RTMP audio seq header failed: {e}"))?;
    }

    let mut file = File::open(path).map_err(|e| format!("open mp4: {e}"))?;
    let mut raw_buf = Vec::new();
    let mut pkt_buf = Vec::new();
    let start_instant = Instant::now();
    let mut ts_base_ms = 0u64;
    let mut last_progress = Instant::now();

    'outer: loop {
        for s in &parsed.samples {
            if *cancel_rx.borrow() {
                let _ = publisher.close().await;
                return Err("cancelled".into());
            }
            let target_ms = ts_base_ms + s.dts_ms;
            if !pace_wait(start_instant, target_ms, &mut cancel_rx).await {
                let _ = publisher.close().await;
                return Err("cancelled".into());
            }

            file.seek(SeekFrom::Start(s.offset))
                .map_err(|e| format!("seek mp4 sample: {e}"))?;
            raw_buf.resize(s.size as usize, 0);
            file.read_exact(&mut raw_buf)
                .map_err(|e| format!("read mp4 sample: {e}"))?;

            pkt_buf.clear();
            let send_res = if s.is_video {
                let frame_type = if s.is_keyframe { 0x17 } else { 0x27 };
                let cts = s.cts_ms.clamp(-0x80_0000, 0x7F_FFFF);
                pkt_buf.reserve(5 + raw_buf.len());
                pkt_buf.push(frame_type);
                pkt_buf.push(0x01); // AVC NALU
                pkt_buf.push(((cts >> 16) & 0xFF) as u8);
                pkt_buf.push(((cts >> 8) & 0xFF) as u8);
                pkt_buf.push((cts & 0xFF) as u8);
                pkt_buf.extend_from_slice(&raw_buf);
                publisher
                    .send_video(target_ms as u32, Bytes::copy_from_slice(&pkt_buf))
                    .await
            } else {
                pkt_buf.reserve(2 + raw_buf.len());
                pkt_buf.push(0xAF);
                pkt_buf.push(0x01); // AAC raw
                pkt_buf.extend_from_slice(&raw_buf);
                publisher
                    .send_audio(target_ms as u32, Bytes::copy_from_slice(&pkt_buf))
                    .await
            };
            if let Err(e) = send_res {
                let _ = publisher.close().await;
                return Err(format!("RTMP send failed: {e}"));
            }

            if last_progress.elapsed() >= Duration::from_millis(500) {
                last_progress = Instant::now();
                let pos_ms = s.dts_ms;
                update_status(|st| {
                    if st.stream_id == stream_id {
                        st.elapsed_ms = pos_ms;
                    }
                });
            }
        }

        if !loop_video {
            break 'outer;
        }
        ts_base_ms += parsed.duration_ms.max(100);
    }

    let _ = publisher.close().await;
    Ok(())
}

// ─── Persistent URL / DASH RTMP Streamer (with seamless part switching) ─────

/// Starts streaming a remote URL / DASH fMP4 source into the reserved RTMP
/// ticket, holding the RTMP connection open across `switch_url_source` updates.
pub fn start_url_push(
    ticket: TsRtmpTicket,
    first_source: UrlSourceSpec,
    on_stopped: Arc<dyn Fn() + Send + Sync>,
) {
    cancel_active("replaced");
    let (cancel_tx, cancel_rx) = watch::channel(false);
    *ACTIVE_PUSH_CANCEL.lock() = Some(cancel_tx);

    let (queue_tx, queue_rx) = mpsc::unbounded_channel();
    *ACTIVE_URL_QUEUE_TX.lock() = Some((ticket.channel_id, queue_tx));

    let init_title = if !first_source.title.is_empty() {
        first_source.title.clone()
    } else {
        ticket.title.clone().unwrap_or_default()
    };

    update_status(|st| {
        *st = TsRtmpPushStatus {
            active: true,
            channel_id: ticket.channel_id,
            stream_id: ticket.stream_id.clone(),
            title: init_title,
            file_path: String::new(),
            file_name: String::new(),
            rtmp_url: ticket.rtmp_url.clone(),
            app: ticket.app.clone(),
            stream_key: ticket.stream_key.clone(),
            has_password: ticket.has_password,
            mode: "url".into(),
            backend: "native_dash".into(),
            elapsed_ms: 0,
            duration_ms: first_source.duration_ms,
            loop_video: false,
            state: "connecting".into(),
            error: None,
            expires_at_ms: 0,
            item_id: first_source.item_id.clone(),
        };
    });

    RUNTIME.spawn(async move {
        let stream_id = ticket.stream_id.clone();
        let cid = ticket.channel_id;
        let res = run_url_push(&ticket, first_source, cancel_rx, queue_rx).await;

        let is_current = PUSH_STATUS.lock().stream_id == stream_id;
        let cancelled = matches!(&res, Err(e) if e == "cancelled");

        if is_current {
            ACTIVE_PUSH_CANCEL.lock().take();
            let mut q_guard = ACTIVE_URL_QUEUE_TX.lock();
            if matches!(&*q_guard, Some((active_cid, _)) if *active_cid == cid) {
                *q_guard = None;
            }
            drop(q_guard);

            update_status(|st| {
                if st.stream_id == stream_id {
                    st.active = false;
                    match &res {
                        Ok(()) => {
                            st.state = "finished".into();
                            st.error = None;
                        }
                        Err(e) if e == "cancelled" => {
                            st.state = "stopped".into();
                            st.error = None;
                        }
                        Err(e) => {
                            st.state = "error".into();
                            st.error = Some(e.clone());
                        }
                    }
                }
            });
        }

        if !cancelled {
            on_stopped();
        }
    });
}

enum ItemOutcome {
    Finished { last_dts_ms: u64 },
    SwitchNow { next: UrlSourceSpec, last_dts_ms: u64 },
}

pub(crate) async fn run_url_push(
    ticket: &TsRtmpTicket,
    first_source: UrlSourceSpec,
    mut cancel_rx: watch::Receiver<bool>,
    mut queue_rx: mpsc::UnboundedReceiver<UrlQueueCmd>,
) -> Result<(), String> {
    let addr = format_rtmp_addr(&ticket.rtmp_host, ticket.rtmp_port);
    let mut publisher = RtmpPublisher::connect(&addr, &ticket.app, &ticket.stream_key)
        .await
        .map_err(|e| format!("RTMP connect failed: {e}"))?;

    let client = Client::builder()
        .connect_timeout(Duration::from_secs(12))
        .build()
        .map_err(|e| format!("HTTP client error: {e}"))?;

    let mut current = first_source;
    let mut ts_base_ms = 0u64;

    loop {
        if *cancel_rx.borrow() {
            let _ = publisher.close().await;
            return Err("cancelled".into());
        }

        let stream_id = ticket.stream_id.clone();
        let cur_item_id = current.item_id.clone();
        let cur_title = if !current.title.is_empty() {
            current.title.clone()
        } else {
            ticket.title.clone().unwrap_or_default()
        };
        let cur_dur = current.duration_ms;

        update_status(|st| {
            if st.stream_id == stream_id {
                st.item_id = cur_item_id.clone();
                st.title = cur_title.clone();
                st.duration_ms = cur_dur;
                st.elapsed_ms = 0;
                st.state = "live".into();
                st.error = None;
            }
        });

        let item_res = stream_url_item(
            &client,
            &mut publisher,
            ticket,
            &current,
            ts_base_ms,
            &mut cancel_rx,
            &mut queue_rx,
        )
        .await;

        match item_res {
            Ok(ItemOutcome::SwitchNow { next, last_dts_ms }) => {
                ts_base_ms = ts_base_ms.saturating_add(last_dts_ms).saturating_add(40);
                current = next;
                continue;
            }
            Ok(ItemOutcome::Finished { last_dts_ms }) => {
                ts_base_ms = ts_base_ms.saturating_add(last_dts_ms).saturating_add(40);
                update_status(|st| {
                    if st.stream_id == stream_id {
                        st.state = "awaiting_next".into();
                    }
                });
                crate::emit_event(TsEvent::RtmpPushItemFinished {
                    channel_id: ticket.channel_id,
                    stream_id: stream_id.clone(),
                    item_id: cur_item_id,
                    ok: true,
                    error: None,
                });

                match wait_next_url_source(&mut queue_rx, &mut cancel_rx).await {
                    Ok(Some(next)) => {
                        current = next;
                        continue;
                    }
                    Ok(None) => {
                        let _ = publisher.close().await;
                        return Ok(());
                    }
                    Err(e) => {
                        let _ = publisher.close().await;
                        return Err(e);
                    }
                }
            }
            Err(e) if e == "cancelled" => {
                let _ = publisher.close().await;
                return Err("cancelled".into());
            }
            Err(e) => {
                // Report item failure and give the queue controller a chance to
                // skip to another item (or stop cleanly).
                crate::emit_event(TsEvent::RtmpPushItemFinished {
                    channel_id: ticket.channel_id,
                    stream_id: stream_id.clone(),
                    item_id: cur_item_id,
                    ok: false,
                    error: Some(e.clone()),
                });
                update_status(|st| {
                    if st.stream_id == stream_id {
                        st.state = "awaiting_next".into();
                        st.error = Some(e.clone());
                    }
                });
                match wait_next_url_source(&mut queue_rx, &mut cancel_rx).await {
                    Ok(Some(next)) => {
                        ts_base_ms = ts_base_ms.saturating_add(1000);
                        current = next;
                        continue;
                    }
                    Ok(None) => {
                        let _ = publisher.close().await;
                        return Err(e);
                    }
                    Err(cancel_err) => {
                        let _ = publisher.close().await;
                        return Err(cancel_err);
                    }
                }
            }
        }
    }
}

async fn wait_next_url_source(
    queue_rx: &mut mpsc::UnboundedReceiver<UrlQueueCmd>,
    cancel_rx: &mut watch::Receiver<bool>,
) -> Result<Option<UrlSourceSpec>, String> {
    let deadline = tokio::time::sleep(Duration::from_secs(15));
    tokio::pin!(deadline);
    loop {
        if *cancel_rx.borrow() {
            return Err("cancelled".into());
        }
        tokio::select! {
            _ = &mut deadline => return Ok(None),
            _ = cancel_rx.changed() => {
                if *cancel_rx.borrow() {
                    return Err("cancelled".into());
                }
            }
            cmd = queue_rx.recv() => {
                match cmd {
                    Some(UrlQueueCmd::Switch(next)) => return Ok(Some(next)),
                    Some(UrlQueueCmd::Finish) | None => return Ok(None),
                }
            }
        }
    }
}

async fn stream_url_item(
    client: &Client,
    publisher: &mut RtmpPublisher,
    ticket: &TsRtmpTicket,
    source: &UrlSourceSpec,
    ts_base_ms: u64,
    cancel_rx: &mut watch::Receiver<bool>,
    queue_rx: &mut mpsc::UnboundedReceiver<UrlQueueCmd>,
) -> Result<ItemOutcome, String> {
    if source.video_urls.is_empty() {
        return Err("No video URL provided".into());
    }

    if !source.audio_urls.is_empty() {
        return stream_dash_dual_item(
            client,
            publisher,
            ticket,
            source,
            ts_base_ms,
            cancel_rx,
            queue_rx,
        )
        .await;
    }

    stream_single_url_item(
        client,
        publisher,
        ticket,
        source,
        ts_base_ms,
        cancel_rx,
        queue_rx,
    )
    .await
}

async fn pace_or_switch(
    start: Instant,
    target_ms: u64,
    cancel_rx: &mut watch::Receiver<bool>,
    queue_rx: &mut mpsc::UnboundedReceiver<UrlQueueCmd>,
) -> Result<Option<UrlSourceSpec>, String> {
    let target = start + Duration::from_millis(target_ms);
    let now = Instant::now();
    if target <= now {
        if *cancel_rx.borrow() {
            return Err("cancelled".into());
        }
        while let Ok(cmd) = queue_rx.try_recv() {
            match cmd {
                UrlQueueCmd::Switch(next) => return Ok(Some(next)),
                UrlQueueCmd::Finish => return Err("cancelled".into()),
            }
        }
        return Ok(None);
    }

    let sleep = tokio::time::sleep(target.duration_since(now));
    tokio::pin!(sleep);
    loop {
        if *cancel_rx.borrow() {
            return Err("cancelled".into());
        }
        tokio::select! {
            _ = &mut sleep => return Ok(None),
            _ = cancel_rx.changed() => {
                if *cancel_rx.borrow() {
                    return Err("cancelled".into());
                }
            }
            cmd = queue_rx.recv() => {
                match cmd {
                    Some(UrlQueueCmd::Switch(next)) => return Ok(Some(next)),
                    Some(UrlQueueCmd::Finish) => return Err("cancelled".into()),
                    None => {}
                }
            }
        }
    }
}

async fn recv_sample_or_ctrl(
    rx: &mut mpsc::Receiver<Result<fmp4::DemuxedSample, String>>,
    cancel_rx: &mut watch::Receiver<bool>,
    queue_rx: &mut mpsc::UnboundedReceiver<UrlQueueCmd>,
) -> Result<Result<Option<fmp4::DemuxedSample>, UrlSourceSpec>, String> {
    loop {
        if *cancel_rx.borrow() {
            return Err("cancelled".into());
        }
        tokio::select! {
            item = rx.recv() => {
                return match item {
                    Some(Ok(s)) => Ok(Ok(Some(s))),
                    Some(Err(e)) => Err(e),
                    None => Ok(Ok(None)),
                };
            }
            _ = cancel_rx.changed() => {
                if *cancel_rx.borrow() {
                    return Err("cancelled".into());
                }
            }
            cmd = queue_rx.recv() => {
                match cmd {
                    Some(UrlQueueCmd::Switch(next)) => return Ok(Err(next)),
                    Some(UrlQueueCmd::Finish) => return Err("cancelled".into()),
                    None => {}
                }
            }
        }
    }
}

async fn send_demuxed_sample(
    publisher: &mut RtmpPublisher,
    sample: &fmp4::DemuxedSample,
    ts_base_ms: u64,
    pkt_buf: &mut Vec<u8>,
) -> Result<(), String> {
    let ts_u32 = ts_base_ms.saturating_add(sample.dts_ms) as u32;
    pkt_buf.clear();
    if sample.is_video {
        let frame_type = if sample.is_keyframe { 0x17 } else { 0x27 };
        let cts = sample.cts_ms.clamp(-0x80_0000, 0x7F_FFFF);
        pkt_buf.reserve(5 + sample.data.len());
        pkt_buf.push(frame_type);
        pkt_buf.push(0x01);
        pkt_buf.push(((cts >> 16) & 0xFF) as u8);
        pkt_buf.push(((cts >> 8) & 0xFF) as u8);
        pkt_buf.push((cts & 0xFF) as u8);
        pkt_buf.extend_from_slice(&sample.data);
        publisher
            .send_video(ts_u32, Bytes::copy_from_slice(pkt_buf))
            .await
            .map_err(|e| format!("RTMP send video failed: {e}"))
    } else {
        pkt_buf.reserve(2 + sample.data.len());
        pkt_buf.push(0xAF);
        pkt_buf.push(0x01);
        pkt_buf.extend_from_slice(&sample.data);
        publisher
            .send_audio(ts_u32, Bytes::copy_from_slice(pkt_buf))
            .await
            .map_err(|e| format!("RTMP send audio failed: {e}"))
    }
}

async fn stream_dash_dual_item(
    client: &Client,
    publisher: &mut RtmpPublisher,
    ticket: &TsRtmpTicket,
    source: &UrlSourceSpec,
    ts_base_ms: u64,
    cancel_rx: &mut watch::Receiver<bool>,
    queue_rx: &mut mpsc::UnboundedReceiver<UrlQueueCmd>,
) -> Result<ItemOutcome, String> {
    let (item_cancel_tx, item_cancel_rx) = watch::channel(false);
    // Propagate global cancel into item_cancel_tx.
    let mut global_cancel_watch = cancel_rx.clone();
    let item_cancel_fwd = item_cancel_tx.clone();
    let cancel_bridge = tokio::spawn(async move {
        while global_cancel_watch.changed().await.is_ok() {
            if *global_cancel_watch.borrow() {
                let _ = item_cancel_fwd.send(true);
                break;
            }
        }
    });

    let (v_init_tx, v_init_rx) = oneshot::channel();
    let (a_init_tx, a_init_rx) = oneshot::channel();
    let (v_tx, mut v_rx) = mpsc::channel(64);
    let (a_tx, mut a_rx) = mpsc::channel(64);

    let v_task = tokio::spawn(fmp4::stream_fmp4_track(
        client.clone(),
        source.video_urls.clone(),
        source.headers.clone(),
        v_init_tx,
        v_tx,
        item_cancel_rx.clone(),
    ));
    let a_task = tokio::spawn(fmp4::stream_fmp4_track(
        client.clone(),
        source.audio_urls.clone(),
        source.headers.clone(),
        a_init_tx,
        a_tx,
        item_cancel_rx,
    ));

    let v_init = tokio::select! {
        res = v_init_rx => res.map_err(|_| "Video init channel closed".to_string())??,
        _ = cancel_rx.changed() => {
            let _ = item_cancel_tx.send(true);
            cancel_bridge.abort();
            let _ = v_task.await;
            let _ = a_task.await;
            return Err("cancelled".into());
        }
        cmd = queue_rx.recv() => {
            if let Some(UrlQueueCmd::Switch(next)) = cmd {
                let _ = item_cancel_tx.send(true);
                cancel_bridge.abort();
                let _ = v_task.await;
                let _ = a_task.await;
                return Ok(ItemOutcome::SwitchNow { next, last_dts_ms: 0 });
            }
            let _ = item_cancel_tx.send(true);
            cancel_bridge.abort();
            let _ = v_task.await;
            let _ = a_task.await;
            return Err("cancelled".into());
        }
    };
    let a_init = tokio::select! {
        res = a_init_rx => res.map_err(|_| "Audio init channel closed".to_string())??,
        _ = cancel_rx.changed() => {
            let _ = item_cancel_tx.send(true);
            cancel_bridge.abort();
            let _ = v_task.await;
            let _ = a_task.await;
            return Err("cancelled".into());
        }
        cmd = queue_rx.recv() => {
            if let Some(UrlQueueCmd::Switch(next)) = cmd {
                let _ = item_cancel_tx.send(true);
                cancel_bridge.abort();
                let _ = v_task.await;
                let _ = a_task.await;
                return Ok(ItemOutcome::SwitchNow { next, last_dts_ms: 0 });
            }
            let _ = item_cancel_tx.send(true);
            cancel_bridge.abort();
            let _ = v_task.await;
            let _ = a_task.await;
            return Err("cancelled".into());
        }
    };

    let meta_props = vec![
        ("width".into(), Amf0Value::Number(v_init.width as f64)),
        ("height".into(), Amf0Value::Number(v_init.height as f64)),
        ("videocodecid".into(), Amf0Value::Number(7.0)),
        ("audiocodecid".into(), Amf0Value::Number(10.0)),
    ];
    publisher
        .send_metadata(meta_props)
        .await
        .map_err(|e| format!("RTMP metadata failed: {e}"))?;
    publisher
        .send_video(ts_base_ms as u32, Bytes::from(v_init.seq_header))
        .await
        .map_err(|e| format!("RTMP video seq header failed: {e}"))?;
    publisher
        .send_audio(ts_base_ms as u32, Bytes::from(a_init.seq_header))
        .await
        .map_err(|e| format!("RTMP audio seq header failed: {e}"))?;

    let stream_id = ticket.stream_id.clone();
    let item_start = Instant::now();
    let mut last_progress = Instant::now();
    let mut last_dts_ms = 0u64;
    let mut pkt_buf = Vec::new();

    let mut next_v: Option<fmp4::DemuxedSample> = None;
    let mut next_a: Option<fmp4::DemuxedSample> = None;
    let mut v_eof = false;
    let mut a_eof = false;

    let outcome = loop {
        if next_v.is_none() && !v_eof {
            match recv_sample_or_ctrl(&mut v_rx, cancel_rx, queue_rx).await? {
                Ok(Some(s)) => next_v = Some(s),
                Ok(None) => v_eof = true,
                Err(next) => break ItemOutcome::SwitchNow { next, last_dts_ms },
            }
        }
        if next_a.is_none() && !a_eof {
            match recv_sample_or_ctrl(&mut a_rx, cancel_rx, queue_rx).await? {
                Ok(Some(s)) => next_a = Some(s),
                Ok(None) => a_eof = true,
                Err(next) => break ItemOutcome::SwitchNow { next, last_dts_ms },
            }
        }

        let chosen = match (&next_v, &next_a) {
            (Some(v), Some(a)) => {
                if v.dts_ms <= a.dts_ms {
                    next_v.take().unwrap()
                } else {
                    next_a.take().unwrap()
                }
            }
            (Some(_), None) => next_v.take().unwrap(),
            (None, Some(_)) => next_a.take().unwrap(),
            (None, None) => break ItemOutcome::Finished { last_dts_ms },
        };

        if let Some(next) = pace_or_switch(item_start, chosen.dts_ms, cancel_rx, queue_rx).await? {
            break ItemOutcome::SwitchNow { next, last_dts_ms };
        }
        last_dts_ms = last_dts_ms.max(chosen.dts_ms);
        send_demuxed_sample(publisher, &chosen, ts_base_ms, &mut pkt_buf).await?;

        if last_progress.elapsed() >= Duration::from_millis(500) {
            last_progress = Instant::now();
            let pos = chosen.dts_ms;
            update_status(|st| {
                if st.stream_id == stream_id {
                    st.elapsed_ms = pos;
                }
            });
        }
    };

    let _ = item_cancel_tx.send(true);
    cancel_bridge.abort();
    let _ = v_task.await;
    let _ = a_task.await;
    Ok(outcome)
}

async fn stream_single_url_item(
    client: &Client,
    publisher: &mut RtmpPublisher,
    ticket: &TsRtmpTicket,
    source: &UrlSourceSpec,
    ts_base_ms: u64,
    cancel_rx: &mut watch::Receiver<bool>,
    queue_rx: &mut mpsc::UnboundedReceiver<UrlQueueCmd>,
) -> Result<ItemOutcome, String> {
    let mut reader = fmp4::ResumableHttpReader::new(
        client.clone(),
        source.video_urls.clone(),
        &source.headers,
    )?;
    let prefix = reader.peek_prefix(12, cancel_rx).await?.to_vec();
    if prefix.len() >= 4 && &prefix[..4] == b"FLV\x01" {
        return Err("Remote FLV streaming requires a progressive MP4 or DASH stream".into());
    }

    // Download progressive MP4 (durl fallback) to a temp file and stream via
    // our existing MP4 demuxer onto the persistent RTMP publisher.
    let bytes = reader.read_all_remaining(cancel_rx).await?;
    let tmp_path = std::env::temp_dir().join(format!(
        "univox_url_{}.mp4",
        voxcore_proto::random_token(8)
    ));
    std::fs::write(&tmp_path, &bytes)
        .map_err(|e| format!("Failed to write temp MP4: {e}"))?;
    let parsed_res = parse_mp4_file(&tmp_path);
    let parsed = match parsed_res {
        Ok(p) => p,
        Err(e) => {
            let _ = std::fs::remove_file(&tmp_path);
            return Err(e);
        }
    };

    let stream_id = ticket.stream_id.clone();
    update_status(|st| {
        if st.stream_id == stream_id {
            st.backend = "native_mp4_url".into();
            if st.duration_ms == 0 {
                st.duration_ms = parsed.duration_ms;
            }
        }
    });

    let mut meta_props = vec![
        ("width".into(), Amf0Value::Number(parsed.width as f64)),
        ("height".into(), Amf0Value::Number(parsed.height as f64)),
        ("videocodecid".into(), Amf0Value::Number(7.0)),
    ];
    if parsed.audio_seq_header.is_some() {
        meta_props.push(("audiocodecid".into(), Amf0Value::Number(10.0)));
    }
    publisher
        .send_metadata(meta_props)
        .await
        .map_err(|e| format!("RTMP metadata failed: {e}"))?;
    publisher
        .send_video(ts_base_ms as u32, parsed.video_seq_header.clone())
        .await
        .map_err(|e| format!("RTMP video seq header failed: {e}"))?;
    if let Some(ref aseq) = parsed.audio_seq_header {
        publisher
            .send_audio(ts_base_ms as u32, aseq.clone())
            .await
            .map_err(|e| format!("RTMP audio seq header failed: {e}"))?;
    }

    let mut file = File::open(&tmp_path).map_err(|e| format!("open temp mp4: {e}"))?;
    let mut raw_buf = Vec::new();
    let mut pkt_buf = Vec::new();
    let item_start = Instant::now();
    let mut last_progress = Instant::now();
    let mut last_dts_ms = 0u64;

    let mut outcome = ItemOutcome::Finished { last_dts_ms: 0 };
    for s in &parsed.samples {
        if let Some(next) = pace_or_switch(item_start, s.dts_ms, cancel_rx, queue_rx).await? {
            outcome = ItemOutcome::SwitchNow { next, last_dts_ms };
            break;
        }
        file.seek(SeekFrom::Start(s.offset))
            .map_err(|e| format!("seek mp4 sample: {e}"))?;
        raw_buf.resize(s.size as usize, 0);
        file.read_exact(&mut raw_buf)
            .map_err(|e| format!("read mp4 sample: {e}"))?;

        let sample = fmp4::DemuxedSample {
            is_video: s.is_video,
            is_keyframe: s.is_keyframe,
            dts_ms: s.dts_ms,
            cts_ms: s.cts_ms,
            data: Bytes::copy_from_slice(&raw_buf),
        };
        send_demuxed_sample(publisher, &sample, ts_base_ms, &mut pkt_buf).await?;
        last_dts_ms = last_dts_ms.max(s.dts_ms);

        if last_progress.elapsed() >= Duration::from_millis(500) {
            last_progress = Instant::now();
            let pos = s.dts_ms;
            update_status(|st| {
                if st.stream_id == stream_id {
                    st.elapsed_ms = pos;
                }
            });
        }
        outcome = ItemOutcome::Finished { last_dts_ms };
    }

    drop(file);
    let _ = std::fs::remove_file(&tmp_path);
    Ok(outcome)
}

async fn pace_wait(
    start: Instant,
    target_ms: u64,
    cancel_rx: &mut watch::Receiver<bool>,
) -> bool {
    let target = start + Duration::from_millis(target_ms);
    let now = Instant::now();
    if target <= now {
        return !*cancel_rx.borrow();
    }
    tokio::select! {
        _ = tokio::time::sleep(target.duration_since(now)) => !*cancel_rx.borrow(),
        _ = cancel_rx.changed() => !*cancel_rx.borrow(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::STATE;
    use async_trait::async_trait;
    use std::io::Write;
    use voxcore_rtmp::{MediaKind, PlayGrant, PublishGrant, RtmpAuthHandler, RtmpServer, RtmpSubscriber, StreamHub};

    fn mp4_box(kind: &[u8; 4], body: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(8 + body.len());
        out.extend_from_slice(&((8 + body.len()) as u32).to_be_bytes());
        out.extend_from_slice(kind);
        out.extend_from_slice(body);
        out
    }

    fn full_box(kind: &[u8; 4], version: u8, flags: [u8; 3], body: &[u8]) -> Vec<u8> {
        let mut inner = Vec::with_capacity(4 + body.len());
        inner.push(version);
        inner.extend_from_slice(&flags);
        inner.extend_from_slice(body);
        mp4_box(kind, &inner)
    }

    fn build_synthetic_mp4() -> Vec<u8> {
        let v_sample0 = vec![0x00, 0x00, 0x00, 0x04, 0x65, 0x88, 0x84, 0x21];
        let v_sample1 = vec![0x00, 0x00, 0x00, 0x04, 0x41, 0x9A, 0x22, 0x11];
        let a_sample0 = vec![0x21, 0x10, 0x04, 0x60];

        let mut mdat_body = Vec::new();
        mdat_body.extend_from_slice(&v_sample0);
        mdat_body.extend_from_slice(&v_sample1);
        mdat_body.extend_from_slice(&a_sample0);

        let ftyp = mp4_box(b"ftyp", b"isom\x00\x00\x02\x00isomiso2avc1mp41");
        let mdat = mp4_box(b"mdat", &mdat_body);
        let mdat_data_start = (ftyp.len() + 8) as u32;

        // Video track (timescale 1000, 2 frames @ 40 ms each = 80 ms)
        let mut mdhd_v = vec![0u8; 20];
        mdhd_v[8..12].copy_from_slice(&1000u32.to_be_bytes());
        mdhd_v[12..16].copy_from_slice(&80u32.to_be_bytes());
        let mut hdlr_v = vec![0u8; 4];
        hdlr_v.extend_from_slice(b"vide");
        hdlr_v.extend_from_slice(&[0u8; 12]);

        let avcc_payload = vec![0x01, 0x64, 0x00, 0x1F, 0xFF, 0xE1, 0x00, 0x02, 0x67, 0x64, 0x01, 0x00, 0x02, 0x68, 0xEE];
        let avcc = mp4_box(b"avcC", &avcc_payload);
        let mut avc1_body = vec![0u8; 78];
        avc1_body[24..26].copy_from_slice(&1280u16.to_be_bytes());
        avc1_body[26..28].copy_from_slice(&720u16.to_be_bytes());
        avc1_body.extend_from_slice(&avcc);
        let avc1 = mp4_box(b"avc1", &avc1_body);
        let mut stsd_v_body = vec![0u8; 4];
        stsd_v_body[0..4].copy_from_slice(&1u32.to_be_bytes());
        stsd_v_body.extend_from_slice(&avc1);
        let stsd_v = full_box(b"stsd", 0, [0; 3], &stsd_v_body);

        let mut stts_v = Vec::new();
        stts_v.extend_from_slice(&1u32.to_be_bytes());
        stts_v.extend_from_slice(&2u32.to_be_bytes());
        stts_v.extend_from_slice(&40u32.to_be_bytes());
        let stts_v = full_box(b"stts", 0, [0; 3], &stts_v);

        let mut stss_v = Vec::new();
        stss_v.extend_from_slice(&1u32.to_be_bytes());
        stss_v.extend_from_slice(&1u32.to_be_bytes());
        let stss_v = full_box(b"stss", 0, [0; 3], &stss_v);

        let mut stsc_v = Vec::new();
        stsc_v.extend_from_slice(&1u32.to_be_bytes());
        stsc_v.extend_from_slice(&1u32.to_be_bytes());
        stsc_v.extend_from_slice(&2u32.to_be_bytes());
        stsc_v.extend_from_slice(&1u32.to_be_bytes());
        let stsc_v = full_box(b"stsc", 0, [0; 3], &stsc_v);

        let mut stsz_v = Vec::new();
        stsz_v.extend_from_slice(&0u32.to_be_bytes());
        stsz_v.extend_from_slice(&2u32.to_be_bytes());
        stsz_v.extend_from_slice(&(v_sample0.len() as u32).to_be_bytes());
        stsz_v.extend_from_slice(&(v_sample1.len() as u32).to_be_bytes());
        let stsz_v = full_box(b"stsz", 0, [0; 3], &stsz_v);

        let mut stco_v = Vec::new();
        stco_v.extend_from_slice(&1u32.to_be_bytes());
        stco_v.extend_from_slice(&mdat_data_start.to_be_bytes());
        let stco_v = full_box(b"stco", 0, [0; 3], &stco_v);

        let mut stbl_v_body = Vec::new();
        stbl_v_body.extend_from_slice(&stsd_v);
        stbl_v_body.extend_from_slice(&stts_v);
        stbl_v_body.extend_from_slice(&stss_v);
        stbl_v_body.extend_from_slice(&stsc_v);
        stbl_v_body.extend_from_slice(&stsz_v);
        stbl_v_body.extend_from_slice(&stco_v);
        let minf_v = mp4_box(b"minf", &mp4_box(b"stbl", &stbl_v_body));
        let mut mdia_v = Vec::new();
        mdia_v.extend_from_slice(&full_box(b"mdhd", 0, [0; 3], &mdhd_v));
        mdia_v.extend_from_slice(&full_box(b"hdlr", 0, [0; 3], &hdlr_v));
        mdia_v.extend_from_slice(&minf_v);
        let trak_v = mp4_box(b"trak", &mp4_box(b"mdia", &mdia_v));

        // Audio track (AAC-LC esds)
        let mut mdhd_a = vec![0u8; 20];
        mdhd_a[8..12].copy_from_slice(&44100u32.to_be_bytes());
        mdhd_a[12..16].copy_from_slice(&1024u32.to_be_bytes());
        let mut hdlr_a = vec![0u8; 4];
        hdlr_a.extend_from_slice(b"soun");
        hdlr_a.extend_from_slice(&[0u8; 12]);

        let esds_body = vec![
            0x03, 0x19, 0x00, 0x01, 0x00, // ES_Descriptor
            0x04, 0x11, 0x40, 0x15, 0x00, 0x00, 0x00, 0x00, 0x01, 0xF4, 0x00, 0x00, 0x01, 0xF4, 0x00, // DecoderConfig
            0x05, 0x02, 0x12, 0x10, // AudioSpecificConfig
        ];
        let esds = full_box(b"esds", 0, [0; 3], &esds_body);
        let mut mp4a_body = vec![0u8; 28];
        mp4a_body.extend_from_slice(&esds);
        let mp4a = mp4_box(b"mp4a", &mp4a_body);
        let mut stsd_a_body = vec![0u8; 4];
        stsd_a_body[0..4].copy_from_slice(&1u32.to_be_bytes());
        stsd_a_body.extend_from_slice(&mp4a);
        let stsd_a = full_box(b"stsd", 0, [0; 3], &stsd_a_body);

        let mut stts_a = Vec::new();
        stts_a.extend_from_slice(&1u32.to_be_bytes());
        stts_a.extend_from_slice(&1u32.to_be_bytes());
        stts_a.extend_from_slice(&1024u32.to_be_bytes());
        let stts_a = full_box(b"stts", 0, [0; 3], &stts_a);

        let mut stsc_a = Vec::new();
        stsc_a.extend_from_slice(&1u32.to_be_bytes());
        stsc_a.extend_from_slice(&1u32.to_be_bytes());
        stsc_a.extend_from_slice(&1u32.to_be_bytes());
        stsc_a.extend_from_slice(&1u32.to_be_bytes());
        let stsc_a = full_box(b"stsc", 0, [0; 3], &stsc_a);

        let mut stsz_a = Vec::new();
        stsz_a.extend_from_slice(&(a_sample0.len() as u32).to_be_bytes());
        stsz_a.extend_from_slice(&1u32.to_be_bytes());
        let stsz_a = full_box(b"stsz", 0, [0; 3], &stsz_a);

        let audio_off = mdat_data_start + v_sample0.len() as u32 + v_sample1.len() as u32;
        let mut stco_a = Vec::new();
        stco_a.extend_from_slice(&1u32.to_be_bytes());
        stco_a.extend_from_slice(&audio_off.to_be_bytes());
        let stco_a = full_box(b"stco", 0, [0; 3], &stco_a);

        let mut stbl_a_body = Vec::new();
        stbl_a_body.extend_from_slice(&stsd_a);
        stbl_a_body.extend_from_slice(&stts_a);
        stbl_a_body.extend_from_slice(&stsc_a);
        stbl_a_body.extend_from_slice(&stsz_a);
        stbl_a_body.extend_from_slice(&stco_a);
        let minf_a = mp4_box(b"minf", &mp4_box(b"stbl", &stbl_a_body));
        let mut mdia_a = Vec::new();
        mdia_a.extend_from_slice(&full_box(b"mdhd", 0, [0; 3], &mdhd_a));
        mdia_a.extend_from_slice(&full_box(b"hdlr", 0, [0; 3], &hdlr_a));
        mdia_a.extend_from_slice(&minf_a);
        let trak_a = mp4_box(b"trak", &mp4_box(b"mdia", &mdia_a));

        let mut moov_body = Vec::new();
        moov_body.extend_from_slice(&trak_v);
        moov_body.extend_from_slice(&trak_a);
        let moov = mp4_box(b"moov", &moov_body);

        let mut out = Vec::new();
        out.extend_from_slice(&ftyp);
        out.extend_from_slice(&mdat);
        out.extend_from_slice(&moov);
        out
    }

    #[test]
    fn mp4_demuxer_parses_avc_and_aac_tracks() {
        let dir = std::env::temp_dir();
        let path = dir.join(format!("univox_test_{}.mp4", voxcore_proto::random_token(6)));
        let bytes = build_synthetic_mp4();
        File::create(&path).unwrap().write_all(&bytes).unwrap();

        let parsed = parse_mp4_file(&path).expect("parse synthetic mp4");
        let _ = std::fs::remove_file(&path);

        assert_eq!(parsed.width, 1280);
        assert_eq!(parsed.height, 720);
        assert_eq!(parsed.duration_ms, 80);
        assert_eq!(&parsed.video_seq_header[..5], &[0x17, 0x00, 0x00, 0x00, 0x00]);
        assert_eq!(
            parsed.audio_seq_header.as_deref(),
            Some(&[0xAF, 0x00, 0x12, 0x10][..])
        );
        assert_eq!(parsed.samples.len(), 3);
        assert!(parsed.samples[0].is_video && parsed.samples[0].is_keyframe);
        assert_eq!(parsed.samples[0].dts_ms, 0);
        assert!(!parsed.samples[1].is_video);
        assert!(parsed.samples[2].is_video && !parsed.samples[2].is_keyframe);
        assert_eq!(parsed.samples[2].dts_ms, 40);
    }

    #[test]
    fn flv_demuxer_parses_extended_timestamps() {
        let dir = std::env::temp_dir();
        let path = dir.join(format!("univox_test_{}.flv", voxcore_proto::random_token(6)));
        let mut flv = Vec::new();
        flv.extend_from_slice(b"FLV\x01\x05\x00\x00\x00\x09");
        flv.extend_from_slice(&0u32.to_be_bytes()); // prev tag 0
        // Tag: video, len=3, ts=0x01000021
        flv.push(9);
        flv.extend_from_slice(&[0x00, 0x00, 0x03]); // size
        flv.extend_from_slice(&[0x00, 0x00, 0x21]); // ts low
        flv.push(0x01); // ts ext
        flv.extend_from_slice(&[0x00, 0x00, 0x00]); // stream id
        flv.extend_from_slice(&[0x17, 0x01, 0xAA]);
        flv.extend_from_slice(&14u32.to_be_bytes());
        File::create(&path).unwrap().write_all(&flv).unwrap();

        let (tags, max_ts) = parse_flv_tags(&path).expect("parse flv");
        let _ = std::fs::remove_file(&path);
        assert_eq!(tags.len(), 1);
        assert_eq!(tags[0].timestamp, 0x0100_0021);
        assert_eq!(max_ts, 0x0100_0021);
    }

    struct TestRtmpAuth {
        hub: Arc<StreamHub>,
    }

    #[async_trait]
    impl RtmpAuthHandler for TestRtmpAuth {
        async fn authorize_publish(
            &self,
            _app: &str,
            stream_key: &str,
        ) -> std::result::Result<PublishGrant, String> {
            if stream_key != "pub_mp4" {
                return Err("bad key".into());
            }
            Ok(PublishGrant {
                stream_id: "s_mp4".into(),
                hub: Arc::clone(&self.hub),
            })
        }

        async fn authorize_play(
            &self,
            _app: &str,
            stream_key: &str,
        ) -> std::result::Result<PlayGrant, String> {
            if stream_key != "play_mp4" {
                return Err("bad key".into());
            }
            let (_tx, rx) = watch::channel(None);
            Ok(PlayGrant {
                stream_id: "s_mp4".into(),
                viewer_id: 1,
                hub: Arc::clone(&self.hub),
                viewer_cancel_rx: rx,
            })
        }

        async fn on_publish_ended(&self, _stream_id: &str, _reason: &str) {}
        async fn on_play_ended(&self, _stream_id: &str, _viewer_id: u64) {}
    }

    #[tokio::test]
    async fn streams_synthetic_mp4_end_to_end_over_rtmp() {
        let hub = Arc::new(StreamHub::new());
        let srv = RtmpServer::bind("127.0.0.1:0", Arc::new(TestRtmpAuth { hub: Arc::clone(&hub) }))
            .await
            .unwrap();
        let addr = srv.local_addr();

        let dir = std::env::temp_dir();
        let path = dir.join(format!("univox_e2e_{}.mp4", voxcore_proto::random_token(6)));
        File::create(&path)
            .unwrap()
            .write_all(&build_synthetic_mp4())
            .unwrap();
        let parsed = parse_mp4_file(&path).unwrap();

        let ticket = TsRtmpTicket {
            stream_id: "s_mp4".into(),
            channel_id: 1,
            app: "live".into(),
            stream_key: "pub_mp4".into(),
            rtmp_host: addr.ip().to_string(),
            rtmp_port: addr.port(),
            rtmp_url: format!("rtmp://{}/live/pub_mp4", addr),
            has_password: false,
            publisher_id: Some(1),
            publisher_nickname: Some("Tester".into()),
            title: Some("TestMP4".into()),
            expires_in_secs: 300,
        };

        let (_cancel_tx, cancel_rx) = watch::channel(false);
        let path_push = path.clone();
        let push_task = tokio::spawn(async move {
            stream_mp4_file(&ticket, &path_push, parsed, false, cancel_rx).await
        });

        // Wait briefly for publish headers, then subscribe and read frames.
        tokio::time::sleep(Duration::from_millis(60)).await;
        let mut sub = RtmpSubscriber::connect(&addr.to_string(), "live", "play_mp4")
            .await
            .unwrap();
        let mut kinds = Vec::new();
        for _ in 0..6 {
            match tokio::time::timeout(Duration::from_secs(2), sub.next_frame()).await {
                Ok(Ok(Some(f))) => kinds.push(f.kind),
                Ok(Ok(None)) => break,
                _ => break,
            }
        }
        assert!(kinds.contains(&MediaKind::Metadata));
        assert!(kinds.contains(&MediaKind::Video));
        assert!(kinds.contains(&MediaKind::Audio));

        push_task.await.unwrap().unwrap();
        let _ = std::fs::remove_file(&path);
        srv.shutdown().await;
    }

    #[tokio::test]
    async fn streams_synthetic_fmp4_dash_and_switches_seamlessly_over_rtmp() {
        let _state_guard = crate::TEST_STATE_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        use crate::fmp4::test_helpers::*;
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpListener;

        let mut p1_v = build_fmp4_video_init();
        p1_v.extend_from_slice(&build_fmp4_video_fragment(0, 1));
        let mut p1_a = build_fmp4_audio_init();
        p1_a.extend_from_slice(&build_fmp4_audio_fragment(0, 1));

        let mut p2_v = build_fmp4_video_init();
        p2_v.extend_from_slice(&build_fmp4_video_fragment(1000, 1));
        let mut p2_a = build_fmp4_audio_init();
        p2_a.extend_from_slice(&build_fmp4_audio_fragment(0, 1));

        let http_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let http_addr = http_listener.local_addr().unwrap();

        let http_task = tokio::spawn(async move {
            loop {
                let Ok((mut sock, _)) = http_listener.accept().await else {
                    break;
                };
                let (p1v, p1a, p2v, p2a) = (p1_v.clone(), p1_a.clone(), p2_v.clone(), p2_a.clone());
                tokio::spawn(async move {
                    let mut req_buf = [0u8; 2048];
                    let n = sock.read(&mut req_buf).await.unwrap_or(0);
                    if n == 0 {
                        return;
                    }
                    let req = String::from_utf8_lossy(&req_buf[..n]);
                    let path = req.lines().next().unwrap_or("").split_whitespace().nth(1).unwrap_or("/");
                    let body: &[u8] = match path {
                        "/p1_v.m4s" => &p1v,
                        "/p1_a.m4s" => &p1a,
                        "/p2_v.m4s" => &p2v,
                        "/p2_a.m4s" => &p2a,
                        _ => b"",
                    };
                    let hdr = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        body.len()
                    );
                    let _ = sock.write_all(hdr.as_bytes()).await;
                    let _ = sock.write_all(body).await;
                });
            }
        });

        let hub = Arc::new(StreamHub::new());
        let srv = RtmpServer::bind("127.0.0.1:0", Arc::new(TestRtmpAuth { hub: Arc::clone(&hub) }))
            .await
            .unwrap();
        let rtmp_addr = srv.local_addr();

        let ticket = TsRtmpTicket {
            stream_id: "s_mp4".into(),
            channel_id: 1,
            app: "live".into(),
            stream_key: "pub_mp4".into(),
            rtmp_host: rtmp_addr.ip().to_string(),
            rtmp_port: rtmp_addr.port(),
            rtmp_url: format!("rtmp://{}/live/pub_mp4", rtmp_addr),
            has_password: false,
            publisher_id: Some(1),
            publisher_nickname: Some("Tester".into()),
            title: Some("BiliDash".into()),
            expires_in_secs: 300,
        };

        let p1_spec = UrlSourceSpec {
            item_id: "p1".into(),
            title: "Part 1".into(),
            video_urls: vec![format!("http://{}/p1_v.m4s", http_addr)],
            audio_urls: vec![format!("http://{}/p1_a.m4s", http_addr)],
            headers: HashMap::new(),
            duration_ms: 100,
        };
        let p2_spec = UrlSourceSpec {
            item_id: "p2".into(),
            title: "Part 2".into(),
            video_urls: vec![format!("http://{}/p2_v.m4s", http_addr)],
            audio_urls: vec![format!("http://{}/p2_a.m4s", http_addr)],
            headers: HashMap::new(),
            duration_ms: 100,
        };

        let (cancel_tx, cancel_rx) = watch::channel(false);
        let (queue_tx, queue_rx) = mpsc::unbounded_channel();
        STATE.lock().pending_events.clear();

        let push_task = tokio::spawn(async move {
            run_url_push(&ticket, p1_spec, cancel_rx, queue_rx).await
        });

        tokio::time::sleep(Duration::from_millis(80)).await;
        let mut sub = RtmpSubscriber::connect(&rtmp_addr.to_string(), "live", "play_mp4")
            .await
            .unwrap();

        // Wait until P1 emits RtmpPushItemFinished, then immediately switch to P2
        // on the SAME RtmpPublisher connection.
        let mut p1_done = false;
        for _ in 0..40 {
            let evs: Vec<TsEvent> = STATE.lock().pending_events.drain(..).collect();
            if evs.iter().any(|e| matches!(
                e,
                TsEvent::RtmpPushItemFinished { item_id, ok: true, .. } if item_id == "p1"
            )) {
                p1_done = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        assert!(p1_done, "P1 must emit rtmp_push_item_finished");

        queue_tx.send(UrlQueueCmd::Switch(p2_spec)).unwrap();

        let mut p2_done = false;
        for _ in 0..40 {
            let evs: Vec<TsEvent> = STATE.lock().pending_events.drain(..).collect();
            if evs.iter().any(|e| matches!(
                e,
                TsEvent::RtmpPushItemFinished { item_id, ok: true, .. } if item_id == "p2"
            )) {
                p2_done = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        assert!(p2_done, "P2 must finish seamlessly on the same connection");
        queue_tx.send(UrlQueueCmd::Finish).unwrap();

        // Verify the single subscriber received frames from BOTH parts (at least 2 metadata frames + video + audio).
        let mut meta_count = 0;
        let mut video_count = 0;
        let mut audio_count = 0;
        while let Ok(Ok(Some(f))) = tokio::time::timeout(Duration::from_millis(250), sub.next_frame()).await {
            match f.kind {
                MediaKind::Metadata => meta_count += 1,
                MediaKind::Video => video_count += 1,
                MediaKind::Audio => audio_count += 1,
            }
        }
        assert!(meta_count >= 2, "expected >=2 metadata frames across switch, got {meta_count}");
        assert!(video_count >= 4, "expected >=4 video frames across switch, got {video_count}");
        assert!(audio_count >= 4, "expected >=4 audio frames across switch, got {audio_count}");

        let _ = cancel_tx.send(true);
        let _ = push_task.await;
        http_task.abort();
        srv.shutdown().await;
    }
}
