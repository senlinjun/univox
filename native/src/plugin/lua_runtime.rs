//! Sandboxed Lua 5.4 runtime (`mlua`) for Univox dynamic plugin packages.
//!
//! Each enabled plugin runs in its own isolated Lua VM with:
//! - Safe standard libraries only (`BASE | TABLE | STRING | MATH | UTF8`)
//! - Dangerous globals stripped (`dofile`, `loadfile`, `collectgarbage`, `load`)
//! - 16 MB memory ceiling (`set_memory_limit`)
//! - Per-invocation instruction budget enforced via `every_nth_instruction`
//! - Auto-disable circuit breaker after `MAX_CONSECUTIVE_FAULTS` failures
//! - Explicit capability/permission enforcement on every `univox.*` API call
//! - Scoped zero-copy `PcmBuffer` UserData for `on_mic_pcm` DSP hooks

use crate::plugin::dsp::{self, DspNodeConfig, DspTarget};
use crate::plugin::{enqueue_timer_fired, push_log};
use crate::vad::FRAME;
use crate::{
    protocol_capabilities, AUDIO_INJECT_GEN, COMMAND_TX, CONNECTION_GENERATION,
    ENTRY_SOUND_PLAYING, RUNTIME, STATE,
};
use mlua::{
    HookTriggers, Lua, LuaOptions, LuaSerdeExt, RegistryKey, StdLib, Table, UserData,
    UserDataMethods, Value, VmState,
};
use parking_lot::Mutex;
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::task::AbortHandle;

pub const LUA_MEM_LIMIT_BYTES: usize = 16 * 1024 * 1024;
pub const EVENT_INSTR_BUDGET: u64 = 500_000;
pub const PCM_INSTR_BUDGET: u64 = 50_000;
pub const MAX_CONSECUTIVE_FAULTS: u32 = 5;
pub const MAX_TIMERS_PER_PLUGIN: usize = 16;
const CHAT_RATE_LIMIT_PER_SEC: usize = 5;
const NOTIFY_RATE_LIMIT_PER_SEC: usize = 3;

static NEXT_TIMER_ID: AtomicU64 = AtomicU64::new(1);

/// Stack-allocated zero-copy wrapper around a 20 ms mono 48 kHz PCM frame
/// (`[f32; 960]`) exposed to Lua `on_mic_pcm(buf)` handlers inside `lua.scope`.
struct PcmBuffer([f32; FRAME]);

impl UserData for PcmBuffer {
    fn add_methods<M: UserDataMethods<Self>>(methods: &mut M) {
        methods.add_method("len", |_, this, ()| Ok(this.0.len()));
        methods.add_method("get", |_, this, idx: usize| {
            if idx == 0 || idx > this.0.len() {
                return Err(mlua::Error::RuntimeError(format!(
                    "pcm index {idx} out of bounds (1..={})",
                    this.0.len()
                )));
            }
            Ok(this.0[idx - 1])
        });
        methods.add_method_mut("set", |_, this, (idx, val): (usize, f32)| {
            if idx == 0 || idx > this.0.len() {
                return Err(mlua::Error::RuntimeError(format!(
                    "pcm index {idx} out of bounds (1..={})",
                    this.0.len()
                )));
            }
            this.0[idx - 1] = if val.is_finite() { val } else { 0.0 };
            Ok(())
        });
        methods.add_method("rms", |_, this, ()| {
            let sum: f32 = this.0.iter().map(|s| s * s).sum();
            Ok((sum / this.0.len() as f32).sqrt())
        });
        methods.add_method_mut("scale", |_, this, gain: f32| {
            let g = if gain.is_finite() {
                gain.clamp(-16.0, 16.0)
            } else {
                1.0
            };
            for s in this.0.iter_mut() {
                *s *= g;
            }
            Ok(())
        });
        methods.add_method_mut("clamp", |_, this, (lo, hi): (f32, f32)| {
            let (a, b) = if lo <= hi { (lo, hi) } else { (hi, lo) };
            for s in this.0.iter_mut() {
                *s = if s.is_finite() { s.clamp(a, b) } else { 0.0 };
            }
            Ok(())
        });
    }
}

/// Shared mutable state checked by Lua API closures on each call.
pub(crate) struct SharedPluginState {
    pub id: String,
    pub version: String,
    pub dir: PathBuf,
    pub permissions: HashSet<String>,
    pub protocols: Vec<String>,
    pub config: serde_json::Value,
    pub generation: u64,
    pub active_timers: HashMap<u64, AbortHandle>,
    pub chat_timestamps: VecDeque<Instant>,
    pub notify_timestamps: VecDeque<Instant>,
    pub has_mic_pcm: bool,
}

impl SharedPluginState {
    pub fn has_perm(&self, perm: &str) -> bool {
        self.permissions.contains(perm)
    }

    pub fn supports_protocol(&self, proto: &str) -> bool {
        if self.protocols.is_empty() || self.protocols.iter().any(|p| p == "*") {
            return true;
        }
        if proto.is_empty() {
            return false;
        }
        self.protocols.iter().any(|p| p == proto)
    }
}

pub struct LuaPluginInner {
    pub lua: Lua,
    pub(crate) shared: Arc<Mutex<SharedPluginState>>,
    instr_budget: Arc<AtomicU64>,
    handlers_key: RegistryKey,
    timers_key: RegistryKey,
    pub consecutive_faults: u32,
    pub fault_disabled: bool,
}

impl LuaPluginInner {
    pub fn new(
        id: String,
        version: String,
        dir: PathBuf,
        entry_rel: &str,
        permissions: HashSet<String>,
        protocols: Vec<String>,
        config: serde_json::Value,
        generation: u64,
    ) -> Result<Self, String> {
        let entry_path = resolve_plugin_path(&dir, entry_rel)?;
        let source = std::fs::read_to_string(&entry_path)
            .map_err(|e| format!("failed to read {}: {e}", entry_path.display()))?;

        let libs = StdLib::TABLE | StdLib::STRING | StdLib::MATH | StdLib::UTF8;
        let lua = Lua::new_with(libs, LuaOptions::default())
            .map_err(|e| format!("lua init error: {e}"))?;
        let _ = lua.set_memory_limit(LUA_MEM_LIMIT_BYTES);

        // Remove unsafe globals so plugins cannot escape the sandbox or freeze GC.
        {
            let globals = lua.globals();
            for name in ["dofile", "loadfile", "collectgarbage", "load"] {
                let _ = globals.set(name, Value::Nil);
            }
        }

        let instr_budget = Arc::new(AtomicU64::new(EVENT_INSTR_BUDGET));
        let budget_hook = Arc::clone(&instr_budget);
        let _ = lua.set_hook(
            HookTriggers::new().every_nth_instruction(1000),
            move |_lua, _debug| {
                let prev = budget_hook.load(Ordering::Relaxed);
                if prev <= 1000 {
                    budget_hook.store(0, Ordering::Relaxed);
                    return Err(mlua::Error::RuntimeError(
                        "instruction budget exceeded".to_string(),
                    ));
                }
                budget_hook.store(prev - 1000, Ordering::Relaxed);
                Ok(VmState::Continue)
            },
        );

        let handlers_tbl = lua
            .create_table()
            .map_err(|e| format!("lua table error: {e}"))?;
        let handlers_key = lua
            .create_registry_value(handlers_tbl)
            .map_err(|e| format!("lua registry error: {e}"))?;

        let timers_tbl = lua
            .create_table()
            .map_err(|e| format!("lua table error: {e}"))?;
        let timers_key = lua
            .create_registry_value(timers_tbl)
            .map_err(|e| format!("lua registry error: {e}"))?;

        let shared = Arc::new(Mutex::new(SharedPluginState {
            id: id.clone(),
            version,
            dir,
            permissions,
            protocols,
            config,
            generation,
            active_timers: HashMap::new(),
            chat_timestamps: VecDeque::new(),
            notify_timestamps: VecDeque::new(),
            has_mic_pcm: false,
        }));

        install_univox_api(&lua, &shared, &handlers_key, &timers_key)
            .map_err(|e| format!("failed to install univox api: {e}"))?;

        instr_budget.store(EVENT_INSTR_BUDGET, Ordering::Relaxed);
        lua.load(&source)
            .set_name(format!("@{id}/{entry_rel}"))
            .exec()
            .map_err(|e| format!("lua load error: {e}"))?;

        Ok(Self {
            lua,
            shared,
            instr_budget,
            handlers_key,
            timers_key,
            consecutive_faults: 0,
            fault_disabled: false,
        })
    }

    pub fn id(&self) -> String {
        self.shared.lock().id.clone()
    }

    pub fn generation(&self) -> u64 {
        self.shared.lock().generation
    }

    pub fn supports_protocol(&self, proto: &str) -> bool {
        self.shared.lock().supports_protocol(proto)
    }

    pub fn has_mic_pcm(&self) -> bool {
        self.shared.lock().has_mic_pcm
    }

    pub fn set_config(&self, config: serde_json::Value) {
        self.shared.lock().config = config.clone();
        let _ = self.call_handlers("config_changed", config);
    }

    pub fn call_handlers(
        &self,
        event_name: &str,
        payload: serde_json::Value,
    ) -> Result<bool, String> {
        self.instr_budget
            .store(EVENT_INSTR_BUDGET, Ordering::Relaxed);
        let handlers_tbl: Table = self
            .lua
            .registry_value(&self.handlers_key)
            .map_err(|e| format!("registry error: {e}"))?;
        let list: Value = handlers_tbl
            .get(event_name)
            .map_err(|e| format!("handlers lookup error: {e}"))?;
        let funcs = match list {
            Value::Table(t) => t,
            _ => return Ok(false),
        };
        let arg = self
            .lua
            .to_value(&payload)
            .map_err(|e| format!("payload encode error: {e}"))?;
        let mut handled = false;
        let len = funcs.raw_len();
        for idx in 1..=len {
            if let Ok(func) = funcs.raw_get::<mlua::Function>(idx) {
                let res: Value = func
                    .call(arg.clone())
                    .map_err(|e| format!("on('{event_name}') error: {e}"))?;
                if matches!(res, Value::Boolean(true)) {
                    handled = true;
                }
            }
        }
        Ok(handled)
    }

    pub fn call_timer(&self, timer_id: u64) -> Result<(), String> {
        self.instr_budget
            .store(EVENT_INSTR_BUDGET, Ordering::Relaxed);
        self.shared.lock().active_timers.remove(&timer_id);
        let timers_tbl: Table = self
            .lua
            .registry_value(&self.timers_key)
            .map_err(|e| format!("timers registry error: {e}"))?;
        let func: Value = timers_tbl
            .raw_get(timer_id as i64)
            .map_err(|e| format!("timer get error: {e}"))?;
        let _ = timers_tbl.raw_set(timer_id as i64, Value::Nil);
        if let Value::Function(f) = func {
            f.call::<()>(())
                .map_err(|e| format!("timer callback error: {e}"))?;
        }
        Ok(())
    }

    pub fn run_mic_pcm(&mut self, frame: &mut [f32; FRAME]) -> Result<(), String> {
        if self.fault_disabled {
            return Ok(());
        }
        self.instr_budget.store(PCM_INSTR_BUDGET, Ordering::Relaxed);
        let handlers_tbl: Table = self
            .lua
            .registry_value(&self.handlers_key)
            .map_err(|e| format!("registry error: {e}"))?;
        let list: Value = handlers_tbl
            .get("mic_pcm")
            .map_err(|e| format!("mic_pcm lookup error: {e}"))?;
        let funcs = match list {
            Value::Table(t) => t,
            _ => return Ok(()),
        };
        let len = funcs.raw_len();
        if len == 0 {
            return Ok(());
        }
        let mut buf = PcmBuffer(*frame);
        let res = self
            .lua
            .scope(|scope| {
                let ud = scope.create_userdata_ref_mut(&mut buf)?;
                for idx in 1..=len {
                    if let Ok(func) = funcs.raw_get::<mlua::Function>(idx) {
                        func.call::<()>(ud.clone())?;
                    }
                }
                Ok(())
            })
            .map_err(|e| format!("mic_pcm error: {e}"));
        if res.is_ok() {
            *frame = buf.0;
        }
        res
    }

    pub fn cleanup(&self) {
        let _ = self.call_handlers("unload", serde_json::json!({}));
        let mut s = self.shared.lock();
        for (_, handle) in s.active_timers.drain() {
            handle.abort();
        }
        let id = s.id.clone();
        drop(s);
        dsp::clear_plugin_dsp(&id);
    }
}

/// Validates and resolves a relative path strictly inside `plugin_dir`.
pub fn resolve_plugin_path(plugin_dir: &Path, rel: &str) -> Result<PathBuf, String> {
    let normalized = rel.replace('\\', "/");
    let trimmed = normalized.trim();
    if trimmed.is_empty() {
        return Err("empty path".to_string());
    }
    let rel_path = Path::new(trimmed);
    if rel_path.is_absolute() || trimmed.contains(':') {
        return Err(format!("absolute path not allowed: {rel}"));
    }
    let mut clean = PathBuf::new();
    for comp in rel_path.components() {
        match comp {
            Component::Normal(p) => clean.push(p),
            Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                return Err(format!("path escapes plugin directory: {rel}"));
            }
        }
    }
    Ok(plugin_dir.join(clean))
}

fn check_rate_limit(timestamps: &mut VecDeque<Instant>, limit: usize) -> bool {
    let now = Instant::now();
    while let Some(front) = timestamps.front() {
        if now.duration_since(*front) >= Duration::from_secs(1) {
            timestamps.pop_front();
        } else {
            break;
        }
    }
    if timestamps.len() >= limit {
        return false;
    }
    timestamps.push_back(now);
    true
}

fn install_univox_api(
    lua: &Lua,
    shared: &Arc<Mutex<SharedPluginState>>,
    handlers_key: &RegistryKey,
    timers_key: &RegistryKey,
) -> mlua::Result<()> {
    let univox = lua.create_table()?;

    // univox.plugin
    {
        let s = shared.lock();
        let meta = lua.create_table()?;
        meta.set("id", s.id.as_str())?;
        meta.set("version", s.version.as_str())?;
        univox.set("plugin", meta)?;
    }

    // univox.log(level, msg)
    {
        let s = Arc::clone(shared);
        univox.set(
            "log",
            lua.create_function(move |_, (level, msg): (String, String)| {
                let id = s.lock().id.clone();
                push_log(&id, &level, &msg);
                Ok(())
            })?,
        )?;
    }

    // univox.config
    {
        let cfg_tbl = lua.create_table()?;
        let s1 = Arc::clone(shared);
        cfg_tbl.set(
            "get",
            lua.create_function(move |lua, key: String| {
                let val = s1
                    .lock()
                    .config
                    .get(&key)
                    .cloned()
                    .unwrap_or(serde_json::Value::Null);
                lua.to_value(&val)
            })?,
        )?;
        let s2 = Arc::clone(shared);
        cfg_tbl.set(
            "all",
            lua.create_function(move |lua, ()| {
                let val = s2.lock().config.clone();
                lua.to_value(&val)
            })?,
        )?;
        univox.set("config", cfg_tbl)?;
    }

    // univox.on(event, fn)
    {
        let s = Arc::clone(shared);
        let h_id = handlers_key.id();
        // Store via global hidden key? Better: clone RegistryKey via create_registry_value?
        // We can read from a hidden closure table created right here!
        let _ = h_id;
        let handlers_tbl: Table = lua.registry_value(handlers_key)?;
        univox.set(
            "on",
            lua.create_function(move |lua, (event, func): (String, mlua::Function)| {
                if event == "mic_pcm" {
                    let mut guard = s.lock();
                    if !guard.has_perm("audio.dsp") {
                        return Err(mlua::Error::RuntimeError(
                            "permission_denied: audio.dsp required for mic_pcm".to_string(),
                        ));
                    }
                    if !guard.has_mic_pcm {
                        guard.has_mic_pcm = true;
                        crate::plugin::mark_mic_pcm_dirty();
                    }
                }
                let list: Table = match handlers_tbl.get::<Value>(event.as_str())? {
                    Value::Table(t) => t,
                    _ => {
                        let t = lua.create_table()?;
                        handlers_tbl.set(event.as_str(), t.clone())?;
                        t
                    }
                };
                let next_idx = list.raw_len() + 1;
                list.raw_set(next_idx, func)?;
                Ok(())
            })?,
        )?;
    }

    // univox.state
    {
        let st_tbl = lua.create_table()?;
        st_tbl.set(
            "connected",
            lua.create_function(|_, ()| Ok(STATE.lock().connected))?,
        )?;
        st_tbl.set(
            "protocol",
            lua.create_function(|_, ()| Ok(STATE.lock().active_protocol.clone()))?,
        )?;
        st_tbl.set(
            "capabilities",
            lua.create_function(|lua, ()| {
                let proto = STATE.lock().active_protocol.clone();
                let caps: Vec<&str> = protocol_capabilities(&proto).to_vec();
                lua.to_value(&caps)
            })?,
        )?;
        st_tbl.set(
            "has_capability",
            lua.create_function(|_, cap: String| {
                let proto = STATE.lock().active_protocol.clone();
                Ok(protocol_capabilities(&proto).contains(&cap.as_str()))
            })?,
        )?;
        st_tbl.set(
            "server_name",
            lua.create_function(|_, ()| Ok(STATE.lock().server_name.clone()))?,
        )?;
        st_tbl.set(
            "own_client_id",
            lua.create_function(|_, ()| Ok(STATE.lock().own_client_id))?,
        )?;
        st_tbl.set(
            "own_channel_id",
            lua.create_function(|_, ()| {
                let s = STATE.lock();
                let cid = s
                    .clients
                    .iter()
                    .find(|c| c.id == s.own_client_id)
                    .map(|c| c.channel_id)
                    .unwrap_or(0);
                Ok(cid)
            })?,
        )?;
        st_tbl.set(
            "channels",
            lua.create_function(|lua, ()| {
                let channels = STATE.lock().channels.clone();
                lua.to_value(&channels)
            })?,
        )?;
        st_tbl.set(
            "clients",
            lua.create_function(|lua, ()| {
                let clients = STATE.lock().clients.clone();
                lua.to_value(&clients)
            })?,
        )?;
        univox.set("state", st_tbl)?;
    }

    // univox.chat
    {
        fn send_chat_msg(
            shared: &Arc<Mutex<SharedPluginState>>,
            mode: u8,
            target_cid: u64,
            msg: String,
        ) -> (bool, Option<String>) {
            {
                let mut guard = shared.lock();
                if !guard.has_perm("chat.send") {
                    return (false, Some("permission_denied".to_string()));
                }
                if !check_rate_limit(&mut guard.chat_timestamps, CHAT_RATE_LIMIT_PER_SEC) {
                    return (false, Some("rate_limited".to_string()));
                }
            }
            if !STATE.lock().connected {
                return (false, Some("not_connected".to_string()));
            }
            let tx = COMMAND_TX.lock().clone();
            match tx {
                Some(tx) => {
                    if tx
                        .send(crate::Command::SendMessage {
                            target_mode: mode,
                            target_cid,
                            message: msg,
                        })
                        .is_err()
                    {
                        (false, Some("not_connected".to_string()))
                    } else {
                        (true, None)
                    }
                }
                None => (false, Some("not_connected".to_string())),
            }
        }

        let chat_tbl = lua.create_table()?;

        let s_ch = Arc::clone(shared);
        chat_tbl.set(
            "send_channel",
            lua.create_function(move |_, msg: String| {
                {
                    let mut guard = s_ch.lock();
                    if !guard.has_perm("chat.send") {
                        return Ok((false, Some("permission_denied".to_string())));
                    }
                    if !check_rate_limit(&mut guard.chat_timestamps, CHAT_RATE_LIMIT_PER_SEC) {
                        return Ok((false, Some("rate_limited".to_string())));
                    }
                }
                let (connected, cid) = {
                    let st = STATE.lock();
                    let ch = st
                        .clients
                        .iter()
                        .find(|c| c.id == st.own_client_id)
                        .map(|c| c.channel_id as u64)
                        .unwrap_or(0);
                    (st.connected, ch)
                };
                if !connected {
                    return Ok((false, Some("not_connected".to_string())));
                }
                let tx = COMMAND_TX.lock().clone();
                if let Some(tx) = tx {
                    if tx
                        .send(crate::Command::SendMessage {
                            target_mode: 2,
                            target_cid: cid,
                            message: msg,
                        })
                        .is_ok()
                    {
                        return Ok((true, None));
                    }
                }
                Ok((false, Some("not_connected".to_string())))
            })?,
        )?;

        let s_srv = Arc::clone(shared);
        chat_tbl.set(
            "send_server",
            lua.create_function(move |_, msg: String| Ok(send_chat_msg(&s_srv, 3, 0, msg)))?,
        )?;

        let s_pm = Arc::clone(shared);
        chat_tbl.set(
            "send_private",
            lua.create_function(move |_, (clid, msg): (u64, String)| {
                Ok(send_chat_msg(&s_pm, 1, clid, msg))
            })?,
        )?;

        let s_sys = Arc::clone(shared);
        chat_tbl.set(
            "system_message",
            lua.create_function(move |_, (conversation, msg): (String, String)| {
                let id = {
                    let guard = s_sys.lock();
                    if !guard.has_perm("chat.send") && !guard.has_perm("commands") {
                        return Ok((false, Some("permission_denied".to_string())));
                    }
                    guard.id.clone()
                };
                crate::emit_event(crate::TsEvent::PluginHostCall {
                    plugin_id: id,
                    action: "chat_system_message".to_string(),
                    payload: serde_json::json!({
                        "conversation": conversation,
                        "message": msg,
                    }),
                });
                Ok((true, None))
            })?,
        )?;
        univox.set("chat", chat_tbl)?;
    }

    // univox.client
    {
        let client_tbl = lua.create_table()?;
        let s_poke = Arc::clone(shared);
        client_tbl.set(
            "poke",
            lua.create_function(move |_, (clid, msg): (u16, String)| {
                if !s_poke.lock().has_perm("moderation") {
                    return Ok((false, Some("permission_denied".to_string())));
                }
                if !STATE.lock().connected {
                    return Ok((false, Some("not_connected".to_string())));
                }
                let proto = STATE.lock().active_protocol.clone();
                if !protocol_capabilities(&proto).contains(&"poke") {
                    return Ok((false, Some("unsupported_by_protocol".to_string())));
                }
                let tx = COMMAND_TX.lock().clone();
                if let Some(tx) = tx {
                    if tx
                        .send(crate::Command::SendPoke {
                            client_id: clid,
                            message: msg,
                        })
                        .is_ok()
                    {
                        return Ok((true, None));
                    }
                }
                Ok((false, Some("not_connected".to_string())))
            })?,
        )?;

        let s_move = Arc::clone(shared);
        client_tbl.set(
            "move",
            lua.create_function(move |_, (clid, cid): (u16, u64)| {
                if !s_move.lock().has_perm("moderation") {
                    return Ok((false, Some("permission_denied".to_string())));
                }
                if !STATE.lock().connected {
                    return Ok((false, Some("not_connected".to_string())));
                }
                let tx = COMMAND_TX.lock().clone();
                if let Some(tx) = tx {
                    if tx
                        .send(crate::Command::MoveChannel {
                            client_id: clid,
                            channel_id: cid,
                            password: None,
                            token: None,
                        })
                        .is_ok()
                    {
                        return Ok((true, None));
                    }
                }
                Ok((false, Some("not_connected".to_string())))
            })?,
        )?;

        let s_kick = Arc::clone(shared);
        client_tbl.set(
            "kick",
            lua.create_function(move |_, (clid, from_server, reason): (u16, bool, String)| {
                if !s_kick.lock().has_perm("moderation") {
                    return Ok((false, Some("permission_denied".to_string())));
                }
                if !STATE.lock().connected {
                    return Ok((false, Some("not_connected".to_string())));
                }
                let tx = COMMAND_TX.lock().clone();
                if let Some(tx) = tx {
                    if tx
                        .send(crate::Command::KickClient {
                            client_id: clid,
                            from_server,
                            reason,
                            token: None,
                        })
                        .is_ok()
                    {
                        return Ok((true, None));
                    }
                }
                Ok((false, Some("not_connected".to_string())))
            })?,
        )?;

        let s_vol = Arc::clone(shared);
        client_tbl.set(
            "set_volume",
            lua.create_function(move |_, (clid, db): (u16, f32)| {
                if !s_vol.lock().has_perm("audio.dsp") {
                    return Ok((false, Some("permission_denied".to_string())));
                }
                crate::api::ts_set_client_volume(clid, db);
                Ok((true, None))
            })?,
        )?;

        let s_pos = Arc::clone(shared);
        client_tbl.set(
            "set_position",
            lua.create_function(move |_, (clid, x, y, enabled): (u16, f32, f32, bool)| {
                if !s_pos.lock().has_perm("audio.dsp") {
                    return Ok((false, Some("permission_denied".to_string())));
                }
                crate::api::ts_set_client_position(clid, x, y, if enabled { 1 } else { 0 });
                Ok((true, None))
            })?,
        )?;

        univox.set("client", client_tbl)?;
    }

    // univox.notify / univox.toast
    {
        let s_n = Arc::clone(shared);
        univox.set(
            "notify",
            lua.create_function(move |_, (title, body): (String, String)| {
                let id = {
                    let mut guard = s_n.lock();
                    if !guard.has_perm("notifications") {
                        return Ok((false, Some("permission_denied".to_string())));
                    }
                    if !check_rate_limit(&mut guard.notify_timestamps, NOTIFY_RATE_LIMIT_PER_SEC) {
                        return Ok((false, Some("rate_limited".to_string())));
                    }
                    guard.id.clone()
                };
                crate::emit_event(crate::TsEvent::PluginHostCall {
                    plugin_id: id,
                    action: "notify".to_string(),
                    payload: serde_json::json!({ "title": title, "body": body }),
                });
                Ok((true, None))
            })?,
        )?;

        let s_t = Arc::clone(shared);
        univox.set(
            "toast",
            lua.create_function(move |_, msg: String| {
                let id = {
                    let mut guard = s_t.lock();
                    if !guard.has_perm("notifications") {
                        return Ok((false, Some("permission_denied".to_string())));
                    }
                    if !check_rate_limit(&mut guard.notify_timestamps, NOTIFY_RATE_LIMIT_PER_SEC) {
                        return Ok((false, Some("rate_limited".to_string())));
                    }
                    guard.id.clone()
                };
                crate::emit_event(crate::TsEvent::PluginHostCall {
                    plugin_id: id,
                    action: "toast".to_string(),
                    payload: serde_json::json!({ "message": msg }),
                });
                Ok((true, None))
            })?,
        )?;
    }

    // univox.audio
    {
        let audio_tbl = lua.create_table()?;
        let s_inj = Arc::clone(shared);
        audio_tbl.set(
            "inject_wav",
            lua.create_function(move |_, (rel_path, opts): (String, Option<Table>)| {
                let dir = {
                    let guard = s_inj.lock();
                    if !guard.has_perm("audio.inject") {
                        return Ok((false, Some("permission_denied".to_string())));
                    }
                    guard.dir.clone()
                };
                if !STATE.lock().connected {
                    return Ok((false, Some("not_connected".to_string())));
                }
                let mut local_echo = true;
                let mut gain = 1.0_f32;
                let mut interrupt = false;
                if let Some(opts) = opts {
                    if let Ok(v) = opts.get::<bool>("local_echo") {
                        local_echo = v;
                    }
                    if let Ok(v) = opts.get::<f32>("gain") {
                        gain = v;
                    }
                    if let Ok(v) = opts.get::<bool>("interrupt") {
                        interrupt = v;
                    }
                }
                if !interrupt && ENTRY_SOUND_PLAYING.load(Ordering::Relaxed) {
                    return Ok((false, Some("already_playing".to_string())));
                }
                let path = match resolve_plugin_path(&dir, &rel_path) {
                    Ok(p) => p,
                    Err(e) => return Ok((false, Some(e))),
                };
                let bytes = match std::fs::read(&path) {
                    Ok(b) => b,
                    Err(e) => return Ok((false, Some(format!("read failed: {e}")))),
                };
                let samples = match crate::parse_wav_pcm(&bytes) {
                    Ok(s) => s,
                    Err(e) => return Ok((false, Some(format!("decode failed: {e}")))),
                };
                let tx = COMMAND_TX.lock().clone();
                match tx {
                    Some(tx) => {
                        if tx
                            .send(crate::Command::InjectAudio {
                                data: samples,
                                echo: local_echo,
                                gain: if gain.is_finite() {
                                    gain.clamp(0.0, 2.0)
                                } else {
                                    1.0
                                },
                                interrupt,
                            })
                            .is_err()
                        {
                            Ok((false, Some("not_connected".to_string())))
                        } else {
                            Ok((true, None))
                        }
                    }
                    None => Ok((false, Some("not_connected".to_string()))),
                }
            })?,
        )?;

        let s_stop = Arc::clone(shared);
        audio_tbl.set(
            "stop_inject",
            lua.create_function(move |_, ()| {
                if !s_stop.lock().has_perm("audio.inject") {
                    return Ok((false, Some("permission_denied".to_string())));
                }
                AUDIO_INJECT_GEN.fetch_add(1, Ordering::SeqCst);
                ENTRY_SOUND_PLAYING.store(false, Ordering::Relaxed);
                if let Some(tx) = COMMAND_TX.lock().clone() {
                    let _ = tx.send(crate::Command::StopInjectAudio);
                }
                Ok((true, None))
            })?,
        )?;

        let s_sfx = Arc::clone(shared);
        audio_tbl.set(
            "play_local_wav",
            lua.create_function(move |_, (rel_path, gain): (String, Option<f32>)| {
                let dir = {
                    let guard = s_sfx.lock();
                    if !guard.has_perm("audio.sfx") {
                        return Ok((false, Some("permission_denied".to_string())));
                    }
                    guard.dir.clone()
                };
                let path = match resolve_plugin_path(&dir, &rel_path) {
                    Ok(p) => p,
                    Err(e) => return Ok((false, Some(e))),
                };
                let bytes = match std::fs::read(&path) {
                    Ok(b) => b,
                    Err(e) => return Ok((false, Some(format!("read failed: {e}")))),
                };
                let samples = match crate::parse_wav_pcm(&bytes) {
                    Ok(s) => s,
                    Err(e) => return Ok((false, Some(format!("decode failed: {e}")))),
                };
                let g = gain.unwrap_or(1.0);
                let rc = crate::api::play_plugin_local_wav_pcm(samples, g);
                if rc == 0 {
                    Ok((true, None))
                } else {
                    Ok((false, Some(format!("sfx error {rc}"))))
                }
            })?,
        )?;

        let set_dsp = |target: DspTarget| {
            let s = Arc::clone(shared);
            move |lua: &Lua, nodes_val: Value| -> mlua::Result<(bool, Option<String>)> {
                let id = {
                    let guard = s.lock();
                    if !guard.has_perm("audio.dsp") {
                        return Ok((false, Some("permission_denied".to_string())));
                    }
                    guard.id.clone()
                };
                let json_val: serde_json::Value = lua.from_value(nodes_val)?;
                let nodes: Vec<DspNodeConfig> = match serde_json::from_value(json_val) {
                    Ok(n) => n,
                    Err(e) => return Ok((false, Some(format!("invalid dsp nodes: {e}")))),
                };
                dsp::set_plugin_dsp(&id, target, nodes);
                Ok((true, None))
            }
        };

        audio_tbl.set("set_mic_dsp", lua.create_function(set_dsp(DspTarget::Mic))?)?;
        audio_tbl.set(
            "set_playback_dsp",
            lua.create_function(set_dsp(DspTarget::Playback))?,
        )?;

        let s_cmic = Arc::clone(shared);
        audio_tbl.set(
            "clear_mic_dsp",
            lua.create_function(move |_, ()| {
                let id = {
                    let guard = s_cmic.lock();
                    if !guard.has_perm("audio.dsp") {
                        return Ok((false, Some("permission_denied".to_string())));
                    }
                    guard.id.clone()
                };
                dsp::set_plugin_dsp(&id, DspTarget::Mic, Vec::new());
                Ok((true, None))
            })?,
        )?;

        let s_cout = Arc::clone(shared);
        audio_tbl.set(
            "clear_playback_dsp",
            lua.create_function(move |_, ()| {
                let id = {
                    let guard = s_cout.lock();
                    if !guard.has_perm("audio.dsp") {
                        return Ok((false, Some("permission_denied".to_string())));
                    }
                    guard.id.clone()
                };
                dsp::set_plugin_dsp(&id, DspTarget::Playback, Vec::new());
                Ok((true, None))
            })?,
        )?;

        audio_tbl.set(
            "playback_rms",
            lua.create_function(|lua, ()| {
                let (l, r) = dsp::read_playback_rms();
                let t = lua.create_table()?;
                t.set("left", l)?;
                t.set("right", r)?;
                Ok(t)
            })?,
        )?;

        univox.set("audio", audio_tbl)?;
    }

    // univox.timer
    {
        let timer_tbl = lua.create_table()?;
        let timers_after_tbl: Table = lua.registry_value(timers_key)?;
        let s_after = Arc::clone(shared);
        timer_tbl.set(
            "after",
            lua.create_function(move |_, (ms, func): (u64, mlua::Function)| {
                let clamped_ms = ms.clamp(10, 3_600_000);
                let timer_id = NEXT_TIMER_ID.fetch_add(1, Ordering::Relaxed);
                let (plugin_id, plugin_gen) = {
                    let guard = s_after.lock();
                    if guard.active_timers.len() >= MAX_TIMERS_PER_PLUGIN {
                        return Ok((Value::Nil, Some("too_many_timers".to_string())));
                    }
                    (guard.id.clone(), guard.generation)
                };
                timers_after_tbl.raw_set(timer_id as i64, func)?;
                let conn_gen = CONNECTION_GENERATION.load(Ordering::SeqCst);
                let handle = RUNTIME
                    .spawn(async move {
                        tokio::time::sleep(Duration::from_millis(clamped_ms)).await;
                        let _ = conn_gen;
                        enqueue_timer_fired(plugin_id, plugin_gen, timer_id);
                    })
                    .abort_handle();
                s_after.lock().active_timers.insert(timer_id, handle);
                Ok((Value::Integer(timer_id as i64), None))
            })?,
        )?;

        let timers_cancel_tbl: Table = lua.registry_value(timers_key)?;
        let s_cancel = Arc::clone(shared);
        timer_tbl.set(
            "cancel",
            lua.create_function(move |_, timer_id: u64| {
                let removed = s_cancel.lock().active_timers.remove(&timer_id);
                let _ = timers_cancel_tbl.raw_set(timer_id as i64, Value::Nil);
                if let Some(handle) = removed {
                    handle.abort();
                    Ok(true)
                } else {
                    Ok(false)
                }
            })?,
        )?;
        univox.set("timer", timer_tbl)?;
    }

    // univox.json
    {
        let json_tbl = lua.create_table()?;
        json_tbl.set(
            "encode",
            lua.create_function(|lua, val: Value| {
                let j: serde_json::Value = match lua.from_value(val) {
                    Ok(v) => v,
                    Err(e) => return Ok((Value::Nil, Some(format!("json encode error: {e}")))),
                };
                match serde_json::to_string(&j) {
                    Ok(s) => Ok((Value::String(lua.create_string(&s)?), None)),
                    Err(e) => Ok((Value::Nil, Some(format!("json encode error: {e}")))),
                }
            })?,
        )?;
        json_tbl.set(
            "decode",
            lua.create_function(|lua, s: String| match serde_json::from_str::<serde_json::Value>(&s) {
                Ok(v) => Ok((lua.to_value(&v)?, None)),
                Err(e) => Ok((Value::Nil, Some(format!("json decode error: {e}")))),
            })?,
        )?;
        univox.set("json", json_tbl)?;
    }

    lua.globals().set("univox", univox)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::plugin::{clear_logs, get_logs_json, invoke_hook, load_plugin, unload_plugin};

    static TEST_GUARD: std::sync::Mutex<()> = std::sync::Mutex::new(());

    fn make_temp_plugin(name: &str, lua_code: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "univox_test_{name}_{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("main.lua"), lua_code).unwrap();
        dir
    }

    #[test]
    fn sandbox_blocks_unsafe_globals() {
        let _g = TEST_GUARD.lock().unwrap_or_else(|e| e.into_inner());
        let dir = make_temp_plugin(
            "sandbox",
            r#"
            assert(io == nil, "io must be nil")
            assert(os == nil, "os must be nil")
            assert(package == nil, "package must be nil")
            assert(debug == nil, "debug must be nil")
            assert(dofile == nil, "dofile must be nil")
            assert(loadfile == nil, "loadfile must be nil")
            assert(load == nil, "load must be nil")
            assert(collectgarbage == nil, "collectgarbage must be nil")
            "#,
        );
        let res = load_plugin("test.sandbox", "1.0.0", dir.to_str().unwrap(), "main.lua", "[]", r#"["*"]"#, "{}");
        assert!(res.is_ok(), "sandbox check failed: {res:?}");
        unload_plugin("test.sandbox");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn infinite_loop_trips_instruction_budget_and_auto_disables() {
        let _g = TEST_GUARD.lock().unwrap_or_else(|e| e.into_inner());
        let dir = make_temp_plugin(
            "loop",
            r#"
            univox.on("command", function(ctx)
                while true do end
            end)
            "#,
        );
        load_plugin(
            "test.loop",
            "1.0.0",
            dir.to_str().unwrap(),
            "main.lua",
            r#"["commands"]"#,
            r#"["*"]"#,
            "{}",
        )
        .unwrap();

        STATE.lock().pending_events.clear();
        for _ in 0..MAX_CONSECUTIVE_FAULTS {
            let err = invoke_hook("test.loop", "command", r#"{"command":"spin"}"#).unwrap_err();
            assert!(err.contains("instruction budget exceeded"), "got: {err}");
        }
        // After 5 faults, the plugin must be auto-disabled and PluginFault emitted.
        let after = invoke_hook("test.loop", "command", r#"{"command":"spin"}"#).unwrap_err();
        assert!(after.contains("not loaded"), "got: {after}");
        let evs: Vec<crate::TsEvent> = STATE.lock().pending_events.drain(..).collect();
        assert!(evs.iter().any(|e| matches!(
            e,
            crate::TsEvent::PluginFault { plugin_id, disabled: true, .. } if plugin_id == "test.loop"
        )));
        clear_logs("test.loop");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn memory_bomb_hits_limit_cleanly() {
        let _g = TEST_GUARD.lock().unwrap_or_else(|e| e.into_inner());
        let dir = make_temp_plugin(
            "membomb",
            r#"
            local t = {}
            for i = 1, 1000000 do
                t[i] = string.rep("x", 256)
            end
            "#,
        );
        let err = load_plugin("test.mem", "1.0.0", dir.to_str().unwrap(), "main.lua", "[]", r#"["*"]"#, "{}")
            .unwrap_err();
        assert!(
            err.contains("not enough memory") || err.contains("memory") || err.contains("instruction"),
            "unexpected error: {err}"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn permissions_and_protocol_and_hooks_and_pcm_buffer_work() {
        let _g = TEST_GUARD.lock().unwrap_or_else(|e| e.into_inner());
        {
            let mut st = STATE.lock();
            st.active_protocol = "voxcore".to_string();
            st.pending_events.clear();
        }

        let dir = make_temp_plugin(
            "full",
            r#"
            local ok, err = univox.client.poke(1, "hi")
            assert(ok == false and err == "permission_denied", "poke must be denied")

            assert(univox.state.protocol() == "voxcore")
            assert(univox.state.has_capability("rtmp_stream") == true)
            assert(univox.state.has_capability("privilege_key") == false)

            local s, jerr = univox.json.encode({ a = 42, b = univox.config.get("greeting") })
            assert(jerr == nil and s ~= nil)
            local dec, derr = univox.json.decode(s)
            assert(derr == nil and dec.a == 42 and dec.b == "yo")

            univox.on("command", function(ctx)
                if ctx.command == "hello" then
                    univox.log("info", "cmd:" .. (ctx.args or ""))
                    univox.chat.system_message("channel", "hi " .. (ctx.args or ""))
                    return true
                end
                return false
            end)

            univox.on("mic_pcm", function(buf)
                assert(buf:len() == 960)
                buf:scale(0.5)
                buf:set(1, 0.25)
            end)
            "#,
        );

        load_plugin(
            "test.full",
            "1.0.0",
            dir.to_str().unwrap(),
            "main.lua",
            r#"["commands","audio.dsp"]"#,
            r#"["voxcore"]"#,
            r#"{"greeting":"yo"}"#,
        )
        .unwrap();

        let res = invoke_hook(
            "test.full",
            "command",
            r#"{"command":"hello","args":"world","conversation":"channel"}"#,
        )
        .unwrap();
        assert_eq!(res["handled"], true);
        assert!(get_logs_json("test.full").contains("cmd:world"));

        let mut frame = [0.5_f32; FRAME];
        crate::plugin::run_mic_pcm_hooks(&mut frame);
        assert!((frame[0] - 0.25).abs() < 1e-6);
        assert!((frame[1] - 0.25).abs() < 1e-6);

        let evs: Vec<crate::TsEvent> = STATE.lock().pending_events.drain(..).collect();
        assert!(evs.iter().any(|e| matches!(
            e,
            crate::TsEvent::PluginHostCall { plugin_id, action, .. }
            if plugin_id == "test.full" && action == "chat_system_message"
        )));

        unload_plugin("test.full");
        clear_logs("test.full");
        STATE.lock().active_protocol.clear();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn path_traversal_rejected() {
        let base = Path::new("/tmp/univox_plug");
        assert!(resolve_plugin_path(base, "../secret.wav").is_err());
        assert!(resolve_plugin_path(base, "/etc/passwd").is_err());
        assert!(resolve_plugin_path(base, "assets\\beep.wav").is_ok());
        assert!(resolve_plugin_path(base, "data/sound_file.wav").is_ok());
    }
}
