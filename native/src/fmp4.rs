//! Pure-Rust streaming ISO-BMFF / fragmented MP4 (`.m4s` DASH) demuxer.
//!
//! Reads an HTTP byte stream box-by-box (`ftyp`/`moov`, then repeated
//! `moof` + `mdat` fragments), keeping memory bounded to a single fragment
//! while extracting FLV-ready AVC/H.264 and AAC frames with normalized
//! timestamps (`0 ms` at the start of the stream).

use crate::rtmp_push::{
    iter_boxes, parse_stsd, read_u32_be, read_u64_be, RawTrack,
};
use bytes::{BufMut, Bytes, BytesMut};
use futures::StreamExt;
use reqwest::header::{HeaderMap, HeaderName, HeaderValue, RANGE};
use reqwest::{Client, StatusCode};
use std::collections::HashMap;
use std::pin::Pin;
use tokio::sync::{mpsc, oneshot, watch};

const MAX_BOX_BYTES: usize = 64 * 1024 * 1024;
const MAX_RANGE_RETRIES: usize = 3;

#[derive(Debug, Clone)]
pub struct TrackInit {
    pub is_video: bool,
    pub timescale: u32,
    pub width: u32,
    pub height: u32,
    pub seq_header: Vec<u8>,
    pub default_sample_duration: u32,
    pub default_sample_size: u32,
    pub default_sample_flags: u32,
    pub track_id: u32,
}

#[derive(Debug, Clone)]
pub struct DemuxedSample {
    pub is_video: bool,
    pub is_keyframe: bool,
    pub dts_ms: u64,
    pub cts_ms: i32,
    pub data: Bytes,
}

type ByteStream = Pin<Box<dyn futures::Stream<Item = Result<Bytes, reqwest::Error>> + Send>>;

/// Incremental HTTP byte reader with backup URL failover and mid-stream
/// `Range` resume for long CDN streams.
pub struct ResumableHttpReader {
    client: Client,
    urls: Vec<String>,
    active_url_idx: usize,
    headers: HeaderMap,
    byte_offset: u64,
    stream: Option<ByteStream>,
    buf: BytesMut,
    eof_clean: bool,
}

impl ResumableHttpReader {
    pub fn new(
        client: Client,
        urls: Vec<String>,
        headers_map: &HashMap<String, String>,
    ) -> Result<Self, String> {
        if urls.is_empty() {
            return Err("No URLs provided".into());
        }
        let mut headers = HeaderMap::new();
        for (k, v) in headers_map {
            if let (Ok(name), Ok(val)) = (
                HeaderName::from_bytes(k.as_bytes()),
                HeaderValue::from_str(v),
            ) {
                headers.insert(name, val);
            }
        }
        Ok(Self {
            client,
            urls,
            active_url_idx: 0,
            headers,
            byte_offset: 0,
            stream: None,
            buf: BytesMut::with_capacity(64 * 1024),
            eof_clean: false,
        })
    }

    async fn open_initial(&mut self) -> Result<(), String> {
        let mut last_err = String::new();
        for (idx, url) in self.urls.iter().enumerate() {
            match self.client.get(url).headers(self.headers.clone()).send().await {
                Ok(resp) if resp.status().is_success() => {
                    self.active_url_idx = idx;
                    self.stream = Some(Box::pin(resp.bytes_stream()));
                    return Ok(());
                }
                Ok(resp) => {
                    last_err = format!("HTTP {} for {}", resp.status(), url);
                }
                Err(e) => {
                    last_err = format!("HTTP error for {}: {e}", url);
                }
            }
        }
        Err(if last_err.is_empty() {
            "Failed to open media URL".into()
        } else {
            last_err
        })
    }

    async fn reopen_with_range(&mut self) -> Result<(), String> {
        if self.byte_offset == 0 {
            return self.open_initial().await;
        }
        let range_val = format!("bytes={}-", self.byte_offset);
        let start_idx = self.active_url_idx;
        let mut last_err = String::new();
        for offset in 0..self.urls.len() {
            let idx = (start_idx + offset) % self.urls.len();
            let url = &self.urls[idx];
            let mut req_headers = self.headers.clone();
            if let Ok(hv) = HeaderValue::from_str(&range_val) {
                req_headers.insert(RANGE, hv);
            }
            match self.client.get(url).headers(req_headers).send().await {
                Ok(resp) if resp.status() == StatusCode::PARTIAL_CONTENT => {
                    self.active_url_idx = idx;
                    self.stream = Some(Box::pin(resp.bytes_stream()));
                    return Ok(());
                }
                Ok(resp) => {
                    last_err = format!("Range resume returned {} for {}", resp.status(), url);
                }
                Err(e) => {
                    last_err = format!("Range resume failed for {}: {e}", url);
                }
            }
        }
        Err(if last_err.is_empty() {
            "Range resume failed".into()
        } else {
            last_err
        })
    }

    async fn fill_at_least(
        &mut self,
        needed: usize,
        cancel_rx: &mut watch::Receiver<bool>,
    ) -> Result<bool, String> {
        if self.stream.is_none() && !self.eof_clean {
            self.open_initial().await?;
        }
        let mut retries = 0usize;
        while self.buf.len() < needed {
            if *cancel_rx.borrow() {
                return Err("cancelled".into());
            }
            let Some(stream) = self.stream.as_mut() else {
                return Ok(false);
            };
            let next_chunk = tokio::select! {
                chunk = stream.next() => chunk,
                _ = cancel_rx.changed() => {
                    if *cancel_rx.borrow() {
                        return Err("cancelled".into());
                    }
                    continue;
                }
            };
            match next_chunk {
                Some(Ok(bytes)) => {
                    if !bytes.is_empty() {
                        self.byte_offset = self.byte_offset.saturating_add(bytes.len() as u64);
                        self.buf.put_slice(&bytes);
                    }
                }
                Some(Err(e)) => {
                    self.stream = None;
                    if retries >= MAX_RANGE_RETRIES {
                        return Err(format!("HTTP stream error: {e}"));
                    }
                    retries += 1;
                    self.reopen_with_range().await?;
                }
                None => {
                    self.stream = None;
                    if self.buf.is_empty() {
                        self.eof_clean = true;
                        return Ok(false);
                    }
                    if retries >= MAX_RANGE_RETRIES {
                        return Err("Unexpected EOF mid-box".into());
                    }
                    retries += 1;
                    if self.reopen_with_range().await.is_err() {
                        return Err("Unexpected EOF mid-box".into());
                    }
                }
            }
        }
        Ok(true)
    }

    async fn read_exact_vec(
        &mut self,
        n: usize,
        cancel_rx: &mut watch::Receiver<bool>,
    ) -> Result<Vec<u8>, String> {
        let ok = self.fill_at_least(n, cancel_rx).await?;
        if !ok || self.buf.len() < n {
            return Err("Unexpected EOF reading box".into());
        }
        Ok(self.buf.split_to(n).to_vec())
    }

    /// Reads the next top-level ISO-BMFF box `(fourcc, body)`. Returns `Ok(None)`
    /// cleanly on EOF at a box boundary.
    pub async fn read_box(
        &mut self,
        cancel_rx: &mut watch::Receiver<bool>,
    ) -> Result<Option<([u8; 4], Vec<u8>)>, String> {
        if !self.fill_at_least(8, cancel_rx).await? {
            if self.buf.is_empty() {
                return Ok(None);
            }
            return Err("Truncated box header at EOF".into());
        }
        let hdr = self.buf.split_to(8);
        let size32 = u32::from_be_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]) as u64;
        let kind: [u8; 4] = [hdr[4], hdr[5], hdr[6], hdr[7]];
        let (header_len, total_size) = if size32 == 1 {
            let ext = self.read_exact_vec(8, cancel_rx).await?;
            let size64 = u64::from_be_bytes(ext.try_into().unwrap());
            (16u64, size64)
        } else if size32 == 0 {
            // Read until clean EOF.
            while self.fill_at_least(self.buf.len() + 65536, cancel_rx).await? {
                if self.buf.len() > MAX_BOX_BYTES {
                    return Err("Unbounded ISO-BMFF box exceeds 64 MiB limit".into());
                }
            }
            let body = self.buf.split().to_vec();
            return Ok(Some((kind, body)));
        } else {
            (8u64, size32)
        };

        if total_size < header_len {
            return Err("Invalid ISO-BMFF box size".into());
        }
        let payload_len = (total_size - header_len) as usize;
        if payload_len > MAX_BOX_BYTES {
            return Err(format!("ISO-BMFF box exceeds {} MiB limit", MAX_BOX_BYTES / (1024 * 1024)));
        }
        let body = if payload_len == 0 {
            Vec::new()
        } else {
            self.read_exact_vec(payload_len, cancel_rx).await?
        };
        Ok(Some((kind, body)))
    }

    /// Reads the first up to `n` bytes without advancing past them (used to
    /// sniff progressive FLV vs MP4 vs fMP4 containers).
    pub async fn peek_prefix(
        &mut self,
        n: usize,
        cancel_rx: &mut watch::Receiver<bool>,
    ) -> Result<&[u8], String> {
        let _ = self.fill_at_least(n, cancel_rx).await?;
        let take = self.buf.len().min(n);
        Ok(&self.buf[..take])
    }

    /// Drains all remaining bytes (used only for progressive MP4 fallback).
    pub async fn read_all_remaining(
        &mut self,
        cancel_rx: &mut watch::Receiver<bool>,
    ) -> Result<Vec<u8>, String> {
        let mut out = self.buf.split().to_vec();
        loop {
            if !self.fill_at_least(1, cancel_rx).await? {
                break;
            }
            out.extend_from_slice(&self.buf.split());
        }
        Ok(out)
    }
}

/// Parses an initialization `moov` box from a single-track DASH `.m4s` stream.
pub fn parse_init_moov(moov_body: &[u8]) -> Result<TrackInit, String> {
    let mut raw = RawTrack::default();
    let mut track_id = 1u32;
    let mut found_trak = false;

    let mut trex_track_id = 0u32;
    let mut default_duration = 0u32;
    let mut default_size = 0u32;
    let mut default_flags = 0u32;

    iter_boxes(moov_body, |kind, body| {
        match &kind {
            b"trak" if !found_trak => {
                found_trak = true;
                iter_boxes(body, |tk_kind, tk_body| {
                    match &tk_kind {
                        b"tkhd" => {
                            if tk_body.len() >= 24 {
                                let ver = tk_body[0];
                                if ver == 0 && tk_body.len() >= 16 {
                                    track_id = read_u32_be(&tk_body[12..16])?;
                                } else if ver == 1 && tk_body.len() >= 24 {
                                    track_id = read_u32_be(&tk_body[20..24])?;
                                }
                            }
                        }
                        b"mdia" => {
                            iter_boxes(tk_body, |md_kind, md_body| {
                                match &md_kind {
                                    b"mdhd" => {
                                        if md_body.len() >= 20 {
                                            let ver = md_body[0];
                                            if ver == 0 && md_body.len() >= 20 {
                                                raw.timescale = read_u32_be(&md_body[12..16])?;
                                            } else if ver == 1 && md_body.len() >= 28 {
                                                raw.timescale = read_u32_be(&md_body[20..24])?;
                                            }
                                        }
                                    }
                                    b"hdlr" => {
                                        if md_body.len() >= 12 {
                                            raw.kind = Some(md_body[8..12].try_into().unwrap());
                                        }
                                    }
                                    b"minf" => {
                                        iter_boxes(md_body, |m2, b2| {
                                            if &m2 == b"stbl" {
                                                iter_boxes(b2, |s_kind, s_body| {
                                                    if &s_kind == b"stsd" {
                                                        parse_stsd(s_body, &mut raw)?;
                                                    }
                                                    Ok(())
                                                })?;
                                            }
                                            Ok(())
                                        })?;
                                    }
                                    _ => {}
                                }
                                Ok(())
                            })?;
                        }
                        _ => {}
                    }
                    Ok(())
                })?;
            }
            b"mvex" => {
                iter_boxes(body, |mk, mb| {
                    if &mk == b"trex" && mb.len() >= 24 {
                        trex_track_id = read_u32_be(&mb[4..8])?;
                        default_duration = read_u32_be(&mb[12..16])?;
                        default_size = read_u32_be(&mb[16..20])?;
                        default_flags = read_u32_be(&mb[20..24])?;
                    }
                    Ok(())
                })?;
            }
            _ => {}
        }
        Ok(())
    })?;

    if !found_trak {
        return Err("fMP4 moov contains no trak box".into());
    }

    let is_video = match raw.kind {
        Some(k) if &k == b"vide" => true,
        Some(k) if &k == b"soun" => false,
        _ => return Err("Unsupported fMP4 track handler".into()),
    };

    let seq_header = if is_video {
        let avcc = raw
            .avcc
            .ok_or_else(|| "fMP4 video track has no avcC (H.264/AVC required)".to_string())?;
        let mut h = Vec::with_capacity(5 + avcc.len());
        h.extend_from_slice(&[0x17, 0x00, 0x00, 0x00, 0x00]);
        h.extend_from_slice(&avcc);
        h
    } else {
        let asc = raw
            .aac_config
            .ok_or_else(|| "fMP4 audio track has no AAC AudioSpecificConfig".to_string())?;
        let mut h = Vec::with_capacity(2 + asc.len());
        h.extend_from_slice(&[0xAF, 0x00]);
        h.extend_from_slice(&asc);
        h
    };

    if trex_track_id != 0 && trex_track_id != track_id {
        default_duration = 0;
        default_size = 0;
        default_flags = 0;
    }

    Ok(TrackInit {
        is_video,
        timescale: raw.timescale.max(1),
        width: raw.width,
        height: raw.height,
        seq_header,
        default_sample_duration: default_duration,
        default_sample_size: default_size,
        default_sample_flags: default_flags,
        track_id,
    })
}

/// Checks whether an AVCC-formatted video sample contains an IDR NALU (type 5).
fn avcc_contains_idr(data: &[u8]) -> bool {
    let mut pos = 0usize;
    while pos + 4 < data.len() {
        let len = u32::from_be_bytes([data[pos], data[pos + 1], data[pos + 2], data[pos + 3]]) as usize;
        pos += 4;
        if len == 0 || pos + len > data.len() {
            break;
        }
        let nal_type = data[pos] & 0x1F;
        if nal_type == 5 {
            return true;
        }
        pos += len;
    }
    false
}

/// Parses one `(moof, mdat)` fragment pair into FLV-ready samples.
pub fn parse_moof_mdat(
    init: &TrackInit,
    moof_body: &[u8],
    mdat_body: &[u8],
    first_dts_ticks: &mut Option<u64>,
    running_dts_ticks: &mut u64,
) -> Result<Vec<DemuxedSample>, String> {
    let mut samples = Vec::new();
    let mdat_bytes = Bytes::copy_from_slice(mdat_body);
    let timescale = init.timescale.max(1) as u64;

    iter_boxes(moof_body, |kind, body| {
        if &kind != b"traf" {
            return Ok(());
        }

        let mut tfhd_track_id = init.track_id;
        let mut def_dur = init.default_sample_duration;
        let mut def_size = init.default_sample_size;
        let mut def_flags = init.default_sample_flags;
        let mut has_tfdt = false;
        let mut tfdt_ticks = 0u64;

        struct TrunRun {
            count: u32,
            version: u8,
            flags: u32,
            first_flags: Option<u32>,
            entries: Vec<TrunEntry>,
        }
        struct TrunEntry {
            duration: Option<u32>,
            size: Option<u32>,
            flags: Option<u32>,
            cts: Option<i32>,
        }
        let mut truns = Vec::<TrunRun>::new();

        iter_boxes(body, |tk, tb| {
            match &tk {
                b"tfhd" => {
                    if tb.len() < 8 {
                        return Err("Truncated tfhd box".into());
                    }
                    let flags = u32::from_be_bytes([0, tb[1], tb[2], tb[3]]);
                    tfhd_track_id = read_u32_be(&tb[4..8])?;
                    let mut off = 8usize;
                    if (flags & 0x01) != 0 {
                        off += 8; // base_data_offset
                    }
                    if (flags & 0x02) != 0 {
                        off += 4; // sample_description_index
                    }
                    if (flags & 0x08) != 0 {
                        def_dur = read_u32_be(tb.get(off..off + 4).unwrap_or(&[]))?;
                        off += 4;
                    }
                    if (flags & 0x10) != 0 {
                        def_size = read_u32_be(tb.get(off..off + 4).unwrap_or(&[]))?;
                        off += 4;
                    }
                    if (flags & 0x20) != 0 {
                        def_flags = read_u32_be(tb.get(off..off + 4).unwrap_or(&[]))?;
                    }
                }
                b"tfdt" => {
                    if tb.len() < 8 {
                        return Err("Truncated tfdt box".into());
                    }
                    let ver = tb[0];
                    has_tfdt = true;
                    tfdt_ticks = if ver == 1 && tb.len() >= 12 {
                        read_u64_be(&tb[4..12])?
                    } else {
                        read_u32_be(&tb[4..8])? as u64
                    };
                }
                b"trun" => {
                    if tb.len() < 8 {
                        return Err("Truncated trun box".into());
                    }
                    let version = tb[0];
                    let flags = u32::from_be_bytes([0, tb[1], tb[2], tb[3]]);
                    let count = read_u32_be(&tb[4..8])?;
                    let mut off = 8usize;
                    if (flags & 0x01) != 0 {
                        off += 4; // data_offset
                    }
                    let first_flags = if (flags & 0x04) != 0 {
                        let f = read_u32_be(tb.get(off..off + 4).unwrap_or(&[]))?;
                        off += 4;
                        Some(f)
                    } else {
                        None
                    };
                    let mut entries = Vec::with_capacity((count as usize).min(4096));
                    for _ in 0..count {
                        let duration = if (flags & 0x100) != 0 {
                            let v = read_u32_be(tb.get(off..off + 4).unwrap_or(&[]))?;
                            off += 4;
                            Some(v)
                        } else {
                            None
                        };
                        let size = if (flags & 0x200) != 0 {
                            let v = read_u32_be(tb.get(off..off + 4).unwrap_or(&[]))?;
                            off += 4;
                            Some(v)
                        } else {
                            None
                        };
                        let sflags = if (flags & 0x400) != 0 {
                            let v = read_u32_be(tb.get(off..off + 4).unwrap_or(&[]))?;
                            off += 4;
                            Some(v)
                        } else {
                            None
                        };
                        let cts = if (flags & 0x800) != 0 {
                            let raw_cts = read_u32_be(tb.get(off..off + 4).unwrap_or(&[]))?;
                            off += 4;
                            Some(if version == 0 {
                                raw_cts as i32
                            } else {
                                raw_cts as i32
                            })
                        } else {
                            None
                        };
                        entries.push(TrunEntry {
                            duration,
                            size,
                            flags: sflags,
                            cts,
                        });
                    }
                    truns.push(TrunRun {
                        count,
                        version,
                        flags,
                        first_flags,
                        entries,
                    });
                }
                _ => {}
            }
            Ok(())
        })?;

        if tfhd_track_id != init.track_id {
            return Ok(());
        }

        let mut dts_ticks = if has_tfdt { tfdt_ticks } else { *running_dts_ticks };
        let base_ticks = *first_dts_ticks.get_or_insert(dts_ticks);
        let mut mdat_off = 0usize;

        for trun in truns {
            let _ = (trun.count, trun.version, trun.flags);
            for (idx, e) in trun.entries.iter().enumerate() {
                let dur = e.duration.unwrap_or(def_dur) as u64;
                let size = e.size.unwrap_or(def_size) as usize;
                let sflags = if idx == 0 {
                    e.flags.or(trun.first_flags).unwrap_or(def_flags)
                } else {
                    e.flags.unwrap_or(def_flags)
                };
                if mdat_off + size > mdat_bytes.len() {
                    return Err(format!(
                        "fMP4 sample out of mdat bounds ({} + {} > {})",
                        mdat_off,
                        size,
                        mdat_bytes.len()
                    ));
                }
                let slice = mdat_bytes.slice(mdat_off..mdat_off + size);
                mdat_off += size;

                let rel_ticks = dts_ticks.saturating_sub(base_ticks);
                let dts_ms = rel_ticks.saturating_mul(1000) / timescale;
                let cts_ms = ((e.cts.unwrap_or(0) as i64) * 1000 / timescale as i64) as i32;

                let is_keyframe = if !init.is_video {
                    true
                } else {
                    let flag_sync = (sflags & 0x0001_0000) == 0 && sflags != 0;
                    let dep_sync = ((sflags >> 24) & 0x03) == 2;
                    flag_sync || dep_sync || avcc_contains_idr(&slice)
                };

                samples.push(DemuxedSample {
                    is_video: init.is_video,
                    is_keyframe,
                    dts_ms,
                    cts_ms,
                    data: slice,
                });
                dts_ticks = dts_ticks.saturating_add(dur);
            }
        }
        *running_dts_ticks = dts_ticks;
        Ok(())
    })?;

    Ok(samples)
}

/// Streams a single-track DASH fMP4 URL into `init_tx` (once) and `sample_tx`
/// fragment-by-fragment until clean EOF or cancellation.
pub async fn stream_fmp4_track(
    client: Client,
    urls: Vec<String>,
    headers: HashMap<String, String>,
    init_tx: oneshot::Sender<Result<TrackInit, String>>,
    sample_tx: mpsc::Sender<Result<DemuxedSample, String>>,
    mut cancel_rx: watch::Receiver<bool>,
) {
    let mut reader = match ResumableHttpReader::new(client, urls, &headers) {
        Ok(r) => r,
        Err(e) => {
            let _ = init_tx.send(Err(e));
            return;
        }
    };

    let mut init_tx = Some(init_tx);
    let mut init: Option<TrackInit> = None;
    let mut pending_moof: Option<Vec<u8>> = None;
    let mut first_dts_ticks: Option<u64> = None;
    let mut running_dts_ticks = 0u64;

    loop {
        if *cancel_rx.borrow() {
            break;
        }
        let next_box = match reader.read_box(&mut cancel_rx).await {
            Ok(Some(b)) => b,
            Ok(None) => break,
            Err(e) => {
                if e != "cancelled" {
                    if let Some(tx) = init_tx.take() {
                        let _ = tx.send(Err(e));
                    } else {
                        let _ = sample_tx.send(Err(e)).await;
                    }
                }
                return;
            }
        };

        let (kind, body) = next_box;
        match &kind {
            b"moov" => match parse_init_moov(&body) {
                Ok(parsed) => {
                    init = Some(parsed.clone());
                    if let Some(tx) = init_tx.take() {
                        let _ = tx.send(Ok(parsed));
                    }
                }
                Err(e) => {
                    if let Some(tx) = init_tx.take() {
                        let _ = tx.send(Err(e));
                    } else {
                        let _ = sample_tx.send(Err(e)).await;
                    }
                    return;
                }
            },
            b"moof" => {
                pending_moof = Some(body);
            }
            b"mdat" => {
                let Some(ref trk_init) = init else {
                    let err = "fMP4 mdat encountered before moov".to_string();
                    if let Some(tx) = init_tx.take() {
                        let _ = tx.send(Err(err));
                    } else {
                        let _ = sample_tx.send(Err(err)).await;
                    }
                    return;
                };
                let Some(moof) = pending_moof.take() else {
                    continue;
                };
                match parse_moof_mdat(
                    trk_init,
                    &moof,
                    &body,
                    &mut first_dts_ticks,
                    &mut running_dts_ticks,
                ) {
                    Ok(samples) => {
                        for s in samples {
                            if *cancel_rx.borrow() {
                                return;
                            }
                            if sample_tx.send(Ok(s)).await.is_err() {
                                return;
                            }
                        }
                    }
                    Err(e) => {
                        let _ = sample_tx.send(Err(e)).await;
                        return;
                    }
                }
            }
            _ => {
                // Skip ftyp, styp, sidx, free, skip, emsg, mfra, etc.
            }
        }
    }

    if let Some(tx) = init_tx.take() {
        let _ = tx.send(Err("Stream ended before moov initialization box".into()));
    }
}

#[cfg(test)]
pub(crate) mod test_helpers {
    pub fn mp4_box(kind: &[u8; 4], body: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(8 + body.len());
        out.extend_from_slice(&((8 + body.len()) as u32).to_be_bytes());
        out.extend_from_slice(kind);
        out.extend_from_slice(body);
        out
    }

    pub fn full_box(kind: &[u8; 4], version: u8, flags: [u8; 3], body: &[u8]) -> Vec<u8> {
        let mut inner = Vec::with_capacity(4 + body.len());
        inner.push(version);
        inner.extend_from_slice(&flags);
        inner.extend_from_slice(body);
        mp4_box(kind, &inner)
    }

    pub fn build_fmp4_video_init() -> Vec<u8> {
        let ftyp = mp4_box(b"ftyp", b"iso5\x00\x00\x02\x00iso6mp41");

        let mut tkhd = vec![0u8; 80];
        tkhd[8..12].copy_from_slice(&1u32.to_be_bytes()); // track_id = 1
        let tkhd_box = full_box(b"tkhd", 0, [0, 0, 3], &tkhd);

        let mut mdhd = vec![0u8; 20];
        mdhd[8..12].copy_from_slice(&1000u32.to_be_bytes()); // timescale = 1000
        let mut hdlr = vec![0u8; 4];
        hdlr.extend_from_slice(b"vide");
        hdlr.extend_from_slice(&[0u8; 12]);

        let avcc_payload = vec![
            0x01, 0x64, 0x00, 0x1F, 0xFF, 0xE1, 0x00, 0x02, 0x67, 0x64, 0x01, 0x00, 0x02, 0x68,
            0xEE,
        ];
        let mut avc1 = vec![0u8; 78];
        avc1[24..26].copy_from_slice(&1280u16.to_be_bytes());
        avc1[26..28].copy_from_slice(&720u16.to_be_bytes());
        avc1.extend_from_slice(&mp4_box(b"avcC", &avcc_payload));
        let mut stsd_body = vec![0u8; 4];
        stsd_body[0..4].copy_from_slice(&1u32.to_be_bytes());
        stsd_body.extend_from_slice(&mp4_box(b"avc1", &avc1));
        let stbl = mp4_box(b"stbl", &full_box(b"stsd", 0, [0; 3], &stsd_body));
        let minf = mp4_box(b"minf", &stbl);
        let mut mdia_body = Vec::new();
        mdia_body.extend_from_slice(&full_box(b"mdhd", 0, [0; 3], &mdhd));
        mdia_body.extend_from_slice(&full_box(b"hdlr", 0, [0; 3], &hdlr));
        mdia_body.extend_from_slice(&minf);
        let mdia = mp4_box(b"mdia", &mdia_body);

        let mut trak_body = Vec::new();
        trak_body.extend_from_slice(&tkhd_box);
        trak_body.extend_from_slice(&mdia);
        let trak = mp4_box(b"trak", &trak_body);

        let mut trex_body = Vec::new();
        trex_body.extend_from_slice(&1u32.to_be_bytes()); // track_id
        trex_body.extend_from_slice(&1u32.to_be_bytes()); // default_sample_description_index
        trex_body.extend_from_slice(&40u32.to_be_bytes()); // default_sample_duration
        trex_body.extend_from_slice(&0u32.to_be_bytes()); // default_sample_size
        trex_body.extend_from_slice(&0x0001_0000u32.to_be_bytes()); // non-sync default
        let mvex = mp4_box(b"mvex", &full_box(b"trex", 0, [0; 3], &trex_body));

        let mut moov_body = Vec::new();
        moov_body.extend_from_slice(&trak);
        moov_body.extend_from_slice(&mvex);
        let moov = mp4_box(b"moov", &moov_body);

        let mut out = Vec::new();
        out.extend_from_slice(&ftyp);
        out.extend_from_slice(&moov);
        out
    }

    pub fn build_fmp4_video_fragment(base_dts_ms: u64, seq: u32) -> Vec<u8> {
        let s0 = vec![0x00, 0x00, 0x00, 0x04, 0x65, 0x88, 0x84, 0x21]; // IDR NALU type 5
        let s1 = vec![0x00, 0x00, 0x00, 0x04, 0x41, 0x9A, 0x22, 0x11]; // non-IDR NALU type 1
        let mut mdat_body = Vec::new();
        mdat_body.extend_from_slice(&s0);
        mdat_body.extend_from_slice(&s1);

        let mfhd = full_box(b"mfhd", 0, [0; 3], &seq.to_be_bytes());
        let tfhd = full_box(b"tfhd", 0, [0x02, 0x00, 0x00], &1u32.to_be_bytes());
        let tfdt = full_box(b"tfdt", 1, [0; 3], &base_dts_ms.to_be_bytes());

        // trun flags: data_offset (0x01) + first_sample_flags (0x04) + size (0x200) + cts (0x800) => 0x000A05
        let mut trun_body = Vec::new();
        trun_body.extend_from_slice(&2u32.to_be_bytes()); // sample count
        trun_body.extend_from_slice(&0i32.to_be_bytes()); // data_offset (ignored in mdat-sequential)
        trun_body.extend_from_slice(&0x0200_0000u32.to_be_bytes()); // first sample sync
        // sample 0: size, cts = -40 (negative CTS tested with v1 signed)
        trun_body.extend_from_slice(&(s0.len() as u32).to_be_bytes());
        trun_body.extend_from_slice(&(-40i32 as u32).to_be_bytes());
        // sample 1: size, cts = 40
        trun_body.extend_from_slice(&(s1.len() as u32).to_be_bytes());
        trun_body.extend_from_slice(&(40i32 as u32).to_be_bytes());
        let trun = full_box(b"trun", 1, [0x00, 0x0A, 0x05], &trun_body);

        let mut traf_body = Vec::new();
        traf_body.extend_from_slice(&tfhd);
        traf_body.extend_from_slice(&tfdt);
        traf_body.extend_from_slice(&trun);
        let traf = mp4_box(b"traf", &traf_body);

        let mut moof_body = Vec::new();
        moof_body.extend_from_slice(&mfhd);
        moof_body.extend_from_slice(&traf);

        let mut out = Vec::new();
        out.extend_from_slice(&mp4_box(b"moof", &moof_body));
        out.extend_from_slice(&mp4_box(b"mdat", &mdat_body));
        out
    }

    pub fn build_fmp4_audio_init() -> Vec<u8> {
        let ftyp = mp4_box(b"ftyp", b"iso5\x00\x00\x02\x00iso6mp41");

        let mut tkhd = vec![0u8; 80];
        tkhd[8..12].copy_from_slice(&2u32.to_be_bytes()); // track_id = 2
        let tkhd_box = full_box(b"tkhd", 0, [0, 0, 3], &tkhd);

        let mut mdhd = vec![0u8; 20];
        mdhd[8..12].copy_from_slice(&44100u32.to_be_bytes());
        let mut hdlr = vec![0u8; 4];
        hdlr.extend_from_slice(b"soun");
        hdlr.extend_from_slice(&[0u8; 12]);

        let esds_body = vec![
            0x03, 0x19, 0x00, 0x01, 0x00,
            0x04, 0x11, 0x40, 0x15, 0x00, 0x00, 0x00, 0x00, 0x01, 0xF4, 0x00, 0x00, 0x01, 0xF4, 0x00,
            0x05, 0x02, 0x12, 0x10,
        ];
        let mut mp4a = vec![0u8; 28];
        mp4a.extend_from_slice(&full_box(b"esds", 0, [0; 3], &esds_body));
        let mut stsd_body = vec![0u8; 4];
        stsd_body[0..4].copy_from_slice(&1u32.to_be_bytes());
        stsd_body.extend_from_slice(&mp4_box(b"mp4a", &mp4a));
        let stbl = mp4_box(b"stbl", &full_box(b"stsd", 0, [0; 3], &stsd_body));
        let minf = mp4_box(b"minf", &stbl);
        let mut mdia_body = Vec::new();
        mdia_body.extend_from_slice(&full_box(b"mdhd", 0, [0; 3], &mdhd));
        mdia_body.extend_from_slice(&full_box(b"hdlr", 0, [0; 3], &hdlr));
        mdia_body.extend_from_slice(&minf);
        let mdia = mp4_box(b"mdia", &mdia_body);

        let mut trak_body = Vec::new();
        trak_body.extend_from_slice(&tkhd_box);
        trak_body.extend_from_slice(&mdia);
        let trak = mp4_box(b"trak", &trak_body);

        let mut trex_body = Vec::new();
        trex_body.extend_from_slice(&2u32.to_be_bytes());
        trex_body.extend_from_slice(&1u32.to_be_bytes());
        trex_body.extend_from_slice(&1024u32.to_be_bytes());
        trex_body.extend_from_slice(&0u32.to_be_bytes());
        trex_body.extend_from_slice(&0x0200_0000u32.to_be_bytes());
        let mvex = mp4_box(b"mvex", &full_box(b"trex", 0, [0; 3], &trex_body));

        let mut moov_body = Vec::new();
        moov_body.extend_from_slice(&trak);
        moov_body.extend_from_slice(&mvex);
        let moov = mp4_box(b"moov", &moov_body);

        let mut out = Vec::new();
        out.extend_from_slice(&ftyp);
        out.extend_from_slice(&moov);
        out
    }

    pub fn build_fmp4_audio_fragment(base_dts_ticks: u64, seq: u32) -> Vec<u8> {
        let a0 = vec![0x21, 0x10, 0x04, 0x60];
        let a1 = vec![0x21, 0x10, 0x04, 0x61];
        let mut mdat_body = Vec::new();
        mdat_body.extend_from_slice(&a0);
        mdat_body.extend_from_slice(&a1);

        let mfhd = full_box(b"mfhd", 0, [0; 3], &seq.to_be_bytes());
        let tfhd = full_box(b"tfhd", 0, [0x02, 0x00, 0x00], &2u32.to_be_bytes());
        let tfdt = full_box(b"tfdt", 0, [0; 3], &(base_dts_ticks as u32).to_be_bytes());

        let mut trun_body = Vec::new();
        trun_body.extend_from_slice(&2u32.to_be_bytes());
        trun_body.extend_from_slice(&(a0.len() as u32).to_be_bytes());
        trun_body.extend_from_slice(&(a1.len() as u32).to_be_bytes());
        let trun = full_box(b"trun", 0, [0x00, 0x02, 0x00], &trun_body);

        let mut traf_body = Vec::new();
        traf_body.extend_from_slice(&tfhd);
        traf_body.extend_from_slice(&tfdt);
        traf_body.extend_from_slice(&trun);
        let traf = mp4_box(b"traf", &traf_body);

        let mut moof_body = Vec::new();
        moof_body.extend_from_slice(&mfhd);
        moof_body.extend_from_slice(&traf);

        let mut out = Vec::new();
        out.extend_from_slice(&mp4_box(b"moof", &moof_body));
        out.extend_from_slice(&mp4_box(b"mdat", &mdat_body));
        out
    }
}

#[cfg(test)]
mod tests {
    use super::test_helpers::*;
    use super::*;

    #[test]
    fn parses_fmp4_video_init_and_multi_fragment_with_tfdt_normalization() {
        let init_bytes = build_fmp4_video_init();
        let mut moov_body = None;
        iter_boxes(&init_bytes, |kind, body| {
            if &kind == b"moov" {
                moov_body = Some(body.to_vec());
            }
            Ok(())
        })
        .unwrap();
        let init = parse_init_moov(&moov_body.unwrap()).expect("parse video moov");
        assert!(init.is_video);
        assert_eq!(init.track_id, 1);
        assert_eq!(init.width, 1280);
        assert_eq!(init.height, 720);
        assert_eq!(init.timescale, 1000);
        assert_eq!(&init.seq_header[..5], &[0x17, 0x00, 0x00, 0x00, 0x00]);

        let frag1 = build_fmp4_video_fragment(5000, 1);
        let frag2 = build_fmp4_video_fragment(5080, 2);
        let mut first_dts = None;
        let mut running = 0u64;
        let mut all = Vec::new();

        for frag in [frag1, frag2] {
            let mut moof = Vec::new();
            let mut mdat = Vec::new();
            iter_boxes(&frag, |kind, body| {
                if &kind == b"moof" {
                    moof = body.to_vec();
                } else if &kind == b"mdat" {
                    mdat = body.to_vec();
                }
                Ok(())
            })
            .unwrap();
            let mut samples =
                parse_moof_mdat(&init, &moof, &mdat, &mut first_dts, &mut running).unwrap();
            all.append(&mut samples);
        }

        assert_eq!(all.len(), 4);
        assert_eq!(all[0].dts_ms, 0);
        assert_eq!(all[0].cts_ms, -40);
        assert!(all[0].is_keyframe);
        assert_eq!(all[1].dts_ms, 40);
        assert_eq!(all[1].cts_ms, 40);
        assert!(!all[1].is_keyframe);
        assert_eq!(all[2].dts_ms, 80);
        assert!(all[2].is_keyframe);
        assert_eq!(all[3].dts_ms, 120);
        assert!(!all[3].is_keyframe);
    }

    #[test]
    fn parses_fmp4_audio_init_and_fragment() {
        let init_bytes = build_fmp4_audio_init();
        let mut moov_body = None;
        iter_boxes(&init_bytes, |kind, body| {
            if &kind == b"moov" {
                moov_body = Some(body.to_vec());
            }
            Ok(())
        })
        .unwrap();
        let init = parse_init_moov(&moov_body.unwrap()).expect("parse audio moov");
        assert!(!init.is_video);
        assert_eq!(init.track_id, 2);
        assert_eq!(init.timescale, 44100);
        assert_eq!(init.seq_header, vec![0xAF, 0x00, 0x12, 0x10]);

        let frag = build_fmp4_audio_fragment(0, 1);
        let mut moof = Vec::new();
        let mut mdat = Vec::new();
        iter_boxes(&frag, |kind, body| {
            if &kind == b"moof" {
                moof = body.to_vec();
            } else if &kind == b"mdat" {
                mdat = body.to_vec();
            }
            Ok(())
        })
        .unwrap();
        let mut first_dts = None;
        let mut running = 0u64;
        let samples = parse_moof_mdat(&init, &moof, &mdat, &mut first_dts, &mut running).unwrap();
        assert_eq!(samples.len(), 2);
        assert_eq!(samples[0].dts_ms, 0);
        assert_eq!(samples[1].dts_ms, 23); // 1024 * 1000 / 44100 = 23 ms
    }
}
