//! Unified Rust plugin host for Univox dynamic JavaScript (QuickJS-NG) plugin packages.
//!
//! Locking discipline:
//! - `PLUGIN_HOST` is never held while awaiting network I/O or holding `STATE`.
//! - The audio send path (`run_mic_pcm_hooks`) reads the lock-free `MIC_PCM_PLUGINS`
//!   `ArcSwap` snapshot and uses `try_lock()` on each slot, never blocking on
//!   `PLUGIN_HOST` or slow JS execution.
//! - The real-time `cpal` output callback only touches the lock-free `ArcSwap`
//!   native DSP chain in `dsp.rs` and never enters `PLUGIN_HOST` or JS.

pub mod dsp;
pub mod js_runtime;

use crate::plugin::js_runtime::{JsPluginInner, MAX_CONSECUTIVE_FAULTS};
use crate::vad::FRAME;
use crate::{emit_event, TsEvent, STATE};
use arc_swap::ArcSwap;
use once_cell::sync::Lazy;
use parking_lot::Mutex;
use serde::Serialize;
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{self, Sender};
use std::sync::Arc;

const MAX_LOGS_PER_PLUGIN: usize = 200;
const MAX_UI_EVENTS: usize = 256;

#[derive(Debug, Clone, Serialize)]
pub struct PluginLogEntry {
    pub ts_ms: u64,
    pub level: String,
    pub message: String,
}

#[derive(Debug, Clone)]
pub struct HttpResponsePayload {
    pub status: u16,
    pub ok: bool,
    pub url: String,
    pub body: String,
    pub headers: HashMap<String, String>,
    pub set_cookies: Vec<String>,
}

static PLUGIN_UI_EVENTS: Lazy<Mutex<VecDeque<serde_json::Value>>> =
    Lazy::new(|| Mutex::new(VecDeque::new()));

static LAST_RTMP_PUSH_SUMMARY: Lazy<Mutex<(String, String, Option<String>)>> =
    Lazy::new(|| Mutex::new((String::new(), String::new(), None)));

static PLUGIN_HOST: Lazy<Mutex<HashMap<String, Arc<Mutex<JsPluginInner>>>>> =
    Lazy::new(|| Mutex::new(HashMap::new()));

static MIC_PCM_PLUGINS: Lazy<ArcSwap<Vec<Arc<Mutex<JsPluginInner>>>>> =
    Lazy::new(|| ArcSwap::from_pointee(Vec::new()));

pub static HAS_SCRIPT_MIC_DSP: AtomicBool = AtomicBool::new(false);

static MIC_PCM_DIRTY: AtomicBool = AtomicBool::new(false);

static PLUGIN_LOGS: Lazy<Mutex<HashMap<String, VecDeque<PluginLogEntry>>>> =
    Lazy::new(|| Mutex::new(HashMap::new()));

static NEXT_PLUGIN_GEN: AtomicU64 = AtomicU64::new(1);

pub(crate) enum PluginWorkerMsg {
    SessionEvent {
        event_type: String,
        payload: serde_json::Value,
        active_protocol: String,
    },
    TimerFired {
        plugin_id: String,
        plugin_gen: u64,
        timer_id: u64,
    },
    HttpResolved {
        plugin_id: String,
        plugin_gen: u64,
        req_id: u64,
        result: Result<HttpResponsePayload, String>,
    },
}

static PLUGIN_WORKER_TX: Lazy<Sender<PluginWorkerMsg>> = Lazy::new(|| {
    let (tx, rx) = mpsc::channel::<PluginWorkerMsg>();
    std::thread::Builder::new()
        .name("univox-plugin-worker".to_string())
        .spawn(move || {
            while let Ok(msg) = rx.recv() {
                match msg {
                    PluginWorkerMsg::SessionEvent {
                        event_type,
                        payload,
                        active_protocol,
                    } => handle_session_event_on_worker(&event_type, &payload, &active_protocol),
                    PluginWorkerMsg::TimerFired {
                        plugin_id,
                        plugin_gen,
                        timer_id,
                    } => handle_timer_on_worker(&plugin_id, plugin_gen, timer_id),
                    PluginWorkerMsg::HttpResolved {
                        plugin_id,
                        plugin_gen,
                        req_id,
                        result,
                    } => handle_http_resolved_on_worker(&plugin_id, plugin_gen, req_id, result),
                }
            }
        })
        .expect("failed to spawn univox-plugin-worker");
    tx
});

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

pub fn push_log(plugin_id: &str, level: &str, message: &str) {
    let mut logs = PLUGIN_LOGS.lock();
    let buf = logs.entry(plugin_id.to_string()).or_default();
    if buf.len() >= MAX_LOGS_PER_PLUGIN {
        buf.pop_front();
    }
    buf.push_back(PluginLogEntry {
        ts_ms: now_ms(),
        level: level.to_string(),
        message: message.to_string(),
    });
}

pub fn get_logs_json(plugin_id: &str) -> String {
    let logs = PLUGIN_LOGS.lock();
    let entries: Vec<&PluginLogEntry> = logs
        .get(plugin_id)
        .map(|q| q.iter().collect())
        .unwrap_or_default();
    serde_json::to_string(&entries).unwrap_or_else(|_| "[]".to_string())
}

pub fn clear_logs(plugin_id: &str) {
    PLUGIN_LOGS.lock().remove(plugin_id);
}

pub fn push_ui_event(ev: serde_json::Value) {
    let mut q = PLUGIN_UI_EVENTS.lock();
    if q.len() >= MAX_UI_EVENTS {
        q.pop_front();
    }
    q.push_back(ev);
}

pub fn poll_ui_events_json() -> String {
    let evs: Vec<serde_json::Value> = PLUGIN_UI_EVENTS.lock().drain(..).collect();
    serde_json::to_string(&evs).unwrap_or_else(|_| "[]".to_string())
}

pub(crate) fn mark_mic_pcm_dirty() {
    MIC_PCM_DIRTY.store(true, Ordering::Release);
}

fn rebuild_mic_pcm_snapshot(host: &HashMap<String, Arc<Mutex<JsPluginInner>>>) {
    let mut list = Vec::new();
    let mut ids: Vec<&String> = host.keys().collect();
    ids.sort();
    for id in ids {
        if let Some(slot) = host.get(id) {
            if let Some(guard) = slot.try_lock() {
                if guard.has_mic_pcm() && !guard.fault_disabled {
                    list.push(Arc::clone(slot));
                }
            } else {
                list.push(Arc::clone(slot));
            }
        }
    }
    let has_any = !list.is_empty();
    MIC_PCM_PLUGINS.store(Arc::new(list));
    HAS_SCRIPT_MIC_DSP.store(has_any, Ordering::Release);
    MIC_PCM_DIRTY.store(false, Ordering::Release);
}

fn refresh_mic_pcm_if_dirty() {
    if MIC_PCM_DIRTY.swap(false, Ordering::AcqRel) {
        let host = PLUGIN_HOST.lock();
        rebuild_mic_pcm_snapshot(&host);
    }
}

pub fn load_plugin(
    id: &str,
    version: &str,
    dir_path: &str,
    entry_rel: &str,
    permissions_json: &str,
    protocols_json: &str,
    config_json: &str,
    allowed_hosts_json: &str,
) -> Result<(), String> {
    let _ = unload_plugin(id);

    let permissions: HashSet<String> = serde_json::from_str(permissions_json)
        .map_err(|e| format!("invalid permissions json: {e}"))?;
    let protocols: Vec<String> = if protocols_json.trim().is_empty() {
        vec!["*".to_string()]
    } else {
        serde_json::from_str(protocols_json).map_err(|e| format!("invalid protocols json: {e}"))?
    };
    let config: serde_json::Value = if config_json.trim().is_empty() {
        serde_json::json!({})
    } else {
        serde_json::from_str(config_json).map_err(|e| format!("invalid config json: {e}"))?
    };
    let allowed_hosts: Vec<String> = if allowed_hosts_json.trim().is_empty() {
        Vec::new()
    } else {
        serde_json::from_str(allowed_hosts_json)
            .map_err(|e| format!("invalid allowed_hosts json: {e}"))?
    };

    let gen = NEXT_PLUGIN_GEN.fetch_add(1, Ordering::Relaxed);
    let inner = JsPluginInner::new(
        id.to_string(),
        version.to_string(),
        PathBuf::from(dir_path),
        entry_rel,
        permissions,
        protocols,
        config,
        allowed_hosts,
        gen,
    )?;

    let slot = Arc::new(Mutex::new(inner));
    {
        let mut host = PLUGIN_HOST.lock();
        host.insert(id.to_string(), slot);
        rebuild_mic_pcm_snapshot(&host);
    }
    push_log(id, "info", "plugin loaded");
    Ok(())
}

pub fn unload_plugin(id: &str) -> bool {
    let removed = {
        let mut host = PLUGIN_HOST.lock();
        let slot = host.remove(id);
        if slot.is_some() {
            rebuild_mic_pcm_snapshot(&host);
        }
        slot
    };
    if let Some(slot) = removed {
        slot.lock().cleanup();
        push_log(id, "info", "plugin unloaded");
        true
    } else {
        dsp::clear_plugin_dsp(id);
        false
    }
}

pub fn set_config(id: &str, config_json: &str) -> bool {
    let config: serde_json::Value = match serde_json::from_str(config_json) {
        Ok(v) => v,
        Err(e) => {
            push_log(id, "error", &format!("invalid config json: {e}"));
            return false;
        }
    };
    let slot = PLUGIN_HOST.lock().get(id).cloned();
    if let Some(slot) = slot {
        slot.lock().set_config(config);
        refresh_mic_pcm_if_dirty();
        true
    } else {
        false
    }
}

pub fn invoke_hook(id: &str, hook: &str, payload_json: &str) -> Result<serde_json::Value, String> {
    let payload: serde_json::Value = if payload_json.trim().is_empty() {
        serde_json::json!({})
    } else {
        serde_json::from_str(payload_json).map_err(|e| format!("invalid payload json: {e}"))?
    };
    let slot = PLUGIN_HOST
        .lock()
        .get(id)
        .cloned()
        .ok_or_else(|| format!("plugin '{id}' is not loaded"))?;

    let result = {
        let mut guard = slot.lock();
        match guard.call_handlers(hook, payload) {
            Ok(handled) => {
                guard.consecutive_faults = 0;
                Ok(serde_json::json!({ "ok": true, "handled": handled }))
            }
            Err(err) => Err((err, record_fault_locked(&mut guard))),
        }
    };
    refresh_mic_pcm_if_dirty();

    match result {
        Ok(v) => Ok(v),
        Err((err, should_disable)) => {
            push_log(id, "error", &err);
            if should_disable {
                disable_faulted_plugin(id, &err);
            }
            Err(err)
        }
    }
}

fn record_fault_locked(guard: &mut JsPluginInner) -> bool {
    guard.consecutive_faults += 1;
    if guard.consecutive_faults >= MAX_CONSECUTIVE_FAULTS {
        guard.fault_disabled = true;
        true
    } else {
        false
    }
}

fn disable_faulted_plugin(id: &str, err: &str) {
    let slot = {
        let mut host = PLUGIN_HOST.lock();
        let s = host.remove(id);
        rebuild_mic_pcm_snapshot(&host);
        s
    };
    if let Some(slot) = slot {
        slot.lock().cleanup();
    } else {
        dsp::clear_plugin_dsp(id);
    }
    push_log(
        id,
        "error",
        &format!("plugin auto-disabled after {MAX_CONSECUTIVE_FAULTS} faults: {err}"),
    );
    emit_event(TsEvent::PluginFault {
        plugin_id: id.to_string(),
        error: err.to_string(),
        disabled: true,
    });
}

/// Non-blocking enqueue of a session event from `emit_event` / `TsConnection`.
pub(crate) fn enqueue_ts_event(ev: &TsEvent, active_protocol: &str) {
    let event_type = match ev {
        TsEvent::Connected { .. } => "connected",
        TsEvent::Disconnected { .. } => "disconnected",
        TsEvent::TextMessage { .. } => "text_message",
        TsEvent::Poke { .. } => "poke",
        TsEvent::ClientJoined { .. } => "client_joined",
        TsEvent::ClientLeft { .. } => "client_left",
        TsEvent::ClientEnterChannel { .. } => "client_enter_channel",
        TsEvent::ClientLeaveChannel { .. } => "client_leave_channel",
        TsEvent::SelfMoved { .. } => "self_moved",
        TsEvent::ChannelsUpdated {} => "channels_updated",
        TsEvent::RtmpStreamStarted { .. } => "rtmp_stream_started",
        TsEvent::RtmpStreamStopped { .. } => "rtmp_stream_stopped",
        TsEvent::RtmpPushItemFinished { .. } => "rtmp_push_item_finished",
        TsEvent::RtmpPushState { status } => {
            let mut last = LAST_RTMP_PUSH_SUMMARY.lock();
            let key = (
                status.stream_id.clone(),
                status.state.clone(),
                status.error.clone(),
            );
            if *last == key {
                return;
            }
            *last = key;
            "rtmp_push_state"
        }
        _ => return,
    };

    if let Ok(payload) = serde_json::to_value(ev) {
        let proto = match ev {
            TsEvent::Connected { protocol, .. } => protocol.clone(),
            _ => active_protocol.to_string(),
        };
        let _ = PLUGIN_WORKER_TX.send(PluginWorkerMsg::SessionEvent {
            event_type: event_type.to_string(),
            payload,
            active_protocol: proto,
        });
    }
}

pub(crate) fn enqueue_timer_fired(plugin_id: String, plugin_gen: u64, timer_id: u64) {
    let _ = PLUGIN_WORKER_TX.send(PluginWorkerMsg::TimerFired {
        plugin_id,
        plugin_gen,
        timer_id,
    });
}

pub(crate) fn enqueue_http_resolved(
    plugin_id: String,
    plugin_gen: u64,
    req_id: u64,
    result: Result<HttpResponsePayload, String>,
) {
    let _ = PLUGIN_WORKER_TX.send(PluginWorkerMsg::HttpResolved {
        plugin_id,
        plugin_gen,
        req_id,
        result,
    });
}

fn handle_session_event_on_worker(
    event_type: &str,
    payload: &serde_json::Value,
    active_protocol: &str,
) {
    let snapshot: Vec<(String, Arc<Mutex<JsPluginInner>>)> = {
        let host = PLUGIN_HOST.lock();
        host.iter().map(|(k, v)| (k.clone(), Arc::clone(v))).collect()
    };
    if snapshot.is_empty() {
        return;
    }

    let proto = if active_protocol.is_empty() {
        STATE.lock().active_protocol.clone()
    } else {
        active_protocol.to_string()
    };

    for (id, slot) in snapshot {
        let fault = {
            let mut guard = slot.lock();
            if guard.fault_disabled {
                continue;
            }
            if !proto.is_empty() && !guard.supports_protocol(&proto) {
                continue;
            }
            if !guard.has_handlers(event_type) {
                continue;
            }
            match guard.call_handlers(event_type, payload.clone()) {
                Ok(_) => {
                    guard.consecutive_faults = 0;
                    None
                }
                Err(err) => Some((err, record_fault_locked(&mut guard))),
            }
        };
        if let Some((err, disable)) = fault {
            push_log(&id, "error", &err);
            if disable {
                disable_faulted_plugin(&id, &err);
            }
        }
    }
    refresh_mic_pcm_if_dirty();
}

fn handle_timer_on_worker(plugin_id: &str, plugin_gen: u64, timer_id: u64) {
    let slot = PLUGIN_HOST.lock().get(plugin_id).cloned();
    let Some(slot) = slot else {
        return;
    };
    let fault = {
        let mut guard = slot.lock();
        if guard.fault_disabled || guard.generation() != plugin_gen {
            return;
        }
        match guard.call_timer(timer_id) {
            Ok(_) => {
                guard.consecutive_faults = 0;
                None
            }
            Err(err) => Some((err, record_fault_locked(&mut guard))),
        }
    };
    refresh_mic_pcm_if_dirty();
    if let Some((err, disable)) = fault {
        push_log(plugin_id, "error", &err);
        if disable {
            disable_faulted_plugin(plugin_id, &err);
        }
    }
}

fn handle_http_resolved_on_worker(
    plugin_id: &str,
    plugin_gen: u64,
    req_id: u64,
    result: Result<HttpResponsePayload, String>,
) {
    let slot = PLUGIN_HOST.lock().get(plugin_id).cloned();
    let Some(slot) = slot else {
        return;
    };
    let fault = {
        let mut guard = slot.lock();
        if guard.fault_disabled || guard.generation() != plugin_gen {
            return;
        }
        match guard.resolve_http(req_id, result) {
            Ok(_) => {
                guard.consecutive_faults = 0;
                None
            }
            Err(err) => Some((err, record_fault_locked(&mut guard))),
        }
    };
    refresh_mic_pcm_if_dirty();
    if let Some((err, disable)) = fault {
        push_log(plugin_id, "error", &err);
        if disable {
            disable_faulted_plugin(plugin_id, &err);
        }
    }
}

/// Runs Tier-2 JS `mic_pcm` hooks on a 20 ms uplink frame.
/// Never blocks on `PLUGIN_HOST`; uses `try_lock()` per slot.
pub fn run_mic_pcm_hooks(frame: &mut [f32; FRAME]) {
    if !HAS_SCRIPT_MIC_DSP.load(Ordering::Relaxed) {
        return;
    }
    refresh_mic_pcm_if_dirty();
    let list = MIC_PCM_PLUGINS.load();
    for slot in list.iter() {
        let Some(mut guard) = slot.try_lock() else {
            continue;
        };
        if guard.fault_disabled || !guard.has_mic_pcm() {
            continue;
        }
        if let Err(err) = guard.run_mic_pcm(frame) {
            let id = guard.id();
            let disable = record_fault_locked(&mut guard);
            drop(guard);
            push_log(&id, "error", &err);
            if disable {
                disable_faulted_plugin(&id, &err);
            }
        } else {
            guard.consecutive_faults = 0;
        }
    }
}
