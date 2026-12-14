//! Sandboxed JavaScript (ES2023+) runtime (`rquickjs` / QuickJS-NG) for
//! Univox dynamic plugin packages.
//!
//! Each enabled plugin runs in its own isolated QuickJS `Runtime` + `Context` with:
//! - Standard ECMAScript intrinsics only (`Context::full` — no filesystem, env, process, or network globals)
//! - 16 MB memory ceiling (`set_memory_limit`) and 512 KB stack ceiling (`set_max_stack_size`)
//! - Per-invocation execution budget enforced via `set_interrupt_handler` (ticks + wall-clock deadline)
//! - Automatic microtask queue draining (`ctx.drain_jobs()`) after script evaluation, event hooks, and timers
//! - Auto-disable circuit breaker after `MAX_CONSECUTIVE_FAULTS` consecutive failures
//! - Explicit capability/permission enforcement on every `univox.*` API call
//! - Zero-allocation reused 0-based (`0..959`) `PcmBuffer` for `mic_pcm` DSP hooks
//! - Sandboxed `univox.require(relPath)` for multi-file `.js` plugins with caching and cycle detection

use crate::plugin::dsp::{self, DspNodeConfig, DspTarget};
use crate::plugin::{enqueue_timer_fired, push_log};
use crate::vad::FRAME;
use crate::{
    protocol_capabilities, AUDIO_INJECT_GEN, COMMAND_TX, CONNECTION_GENERATION,
    ENTRY_SOUND_PLAYING, RUNTIME, STATE,
};
use parking_lot::Mutex;
use rquickjs::context::EvalOptions;
use rquickjs::function::Opt;
use rquickjs::{
    Array, CatchResultExt, CaughtError, Context, Ctx, Error as JsError, Exception, Function,
    JsLifetime, Object, Runtime, Value,
};
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::task::AbortHandle;

pub const JS_MEM_LIMIT_BYTES: usize = 16 * 1024 * 1024;
pub const JS_MAX_STACK_BYTES: usize = 512 * 1024;
pub const MAX_CONSECUTIVE_FAULTS: u32 = 5;
pub const MAX_TIMERS_PER_PLUGIN: usize = 16;
pub const MAX_REQUIRE_FILE_BYTES: usize = 1024 * 1024;

const EVENT_MAX_TICKS: u64 = 5_000;
const EVENT_TIMEOUT_MS: u64 = 200;
const PCM_MAX_TICKS: u64 = 200;
const PCM_TIMEOUT_MS: u64 = 8;
const CHAT_RATE_LIMIT_PER_SEC: usize = 5;
const NOTIFY_RATE_LIMIT_PER_SEC: usize = 3;

static NEXT_TIMER_ID: AtomicU64 = AtomicU64::new(1);

/// Hidden per-runtime registry stored in QuickJS `UserDataMap` so handlers,
/// timer callbacks, cached modules, and the reusable `PcmBuffer` object are
/// unreachable from user JavaScript and dropped cleanly before `JS_FreeRuntime`.
struct PluginRegistry<'js>(Object<'js>);

unsafe impl<'js> JsLifetime<'js> for PluginRegistry<'js> {
    type Changed<'to> = PluginRegistry<'to>;
}

/// Shared execution budget state checked by the QuickJS interrupt handler.
struct InterruptState {
    epoch: Instant,
    start_us: AtomicU64,
    ticks_remaining: AtomicU64,
    deadline_us: AtomicU64,
    triggered: AtomicBool,
}

impl InterruptState {
    fn new() -> Self {
        Self {
            epoch: Instant::now(),
            start_us: AtomicU64::new(0),
            ticks_remaining: AtomicU64::new(EVENT_MAX_TICKS),
            deadline_us: AtomicU64::new(EVENT_TIMEOUT_MS * 1000),
            triggered: AtomicBool::new(false),
        }
    }

    fn arm(&self, max_ticks: u64, timeout_ms: u64) {
        let now_us = self.epoch.elapsed().as_micros() as u64;
        self.start_us.store(now_us, Ordering::Relaxed);
        self.ticks_remaining.store(max_ticks, Ordering::Relaxed);
        self.deadline_us
            .store(timeout_ms.saturating_mul(1000), Ordering::Relaxed);
        self.triggered.store(false, Ordering::Release);
    }

    fn check_interrupt(&self) -> bool {
        let prev = self.ticks_remaining.load(Ordering::Relaxed);
        if prev == 0 {
            self.triggered.store(true, Ordering::Release);
            return true;
        }
        self.ticks_remaining.store(prev - 1, Ordering::Relaxed);
        let elapsed_us = (self.epoch.elapsed().as_micros() as u64)
            .saturating_sub(self.start_us.load(Ordering::Relaxed));
        if elapsed_us >= self.deadline_us.load(Ordering::Relaxed) {
            self.triggered.store(true, Ordering::Release);
            return true;
        }
        false
    }
}

/// Shared mutable state checked by `univox.*` API closures on each call.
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
    pub loading_stack: Vec<String>,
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

/// Drop guard that pops the current module path from `SharedPluginState::loading_stack`.
struct LoadingStackGuard {
    shared: Arc<Mutex<SharedPluginState>>,
}

impl Drop for LoadingStackGuard {
    fn drop(&mut self) {
        self.shared.lock().loading_stack.pop();
    }
}

/// Per-plugin isolated JavaScript VM wrapper.
///
/// Field drop order matters: `context` MUST precede `runtime` so the `JSContext`
/// is freed before `JSRuntime` (and `RuntimeOpaque`'s `UserDataMap`).
pub struct JsPluginInner {
    pub context: Context,
    pub runtime: Runtime,
    pub(crate) shared: Arc<Mutex<SharedPluginState>>,
    interrupt: Arc<InterruptState>,
    pcm_slot: Arc<Mutex<Option<[f32; FRAME]>>>,
    pub consecutive_faults: u32,
    pub fault_disabled: bool,
}

impl JsPluginInner {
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
        let entry_rel_norm = normalize_rel_cache_key(entry_rel)?;
        let source = std::fs::read_to_string(&entry_path)
            .map_err(|e| format!("failed to read {}: {e}", entry_path.display()))?;

        let runtime = Runtime::new().map_err(|e| format!("js runtime init error: {e}"))?;
        runtime.set_memory_limit(JS_MEM_LIMIT_BYTES);
        runtime.set_max_stack_size(JS_MAX_STACK_BYTES);

        let interrupt = Arc::new(InterruptState::new());
        let interrupt_hook = Arc::clone(&interrupt);
        runtime.set_interrupt_handler(Some(Box::new(move || interrupt_hook.check_interrupt())));

        let log_id = id.clone();
        runtime.set_host_promise_rejection_tracker(Some(Box::new(
            move |ctx, _promise, reason, is_handled| {
                if !is_handled {
                    let msg = format_js_value(&ctx, &reason);
                    push_log(&log_id, "error", &format!("unhandled promise rejection: {msg}"));
                }
            },
        )));

        let context = Context::full(&runtime).map_err(|e| format!("js context init error: {e}"))?;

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
            loading_stack: Vec::new(),
        }));
        let pcm_slot: Arc<Mutex<Option<[f32; FRAME]>>> = Arc::new(Mutex::new(None));

        let init_res: Result<(), String> = context.with(|ctx| {
            let reg = Object::new(ctx.clone())
                .map_err(|e| format_js_error(&ctx, e, &interrupt))?;
            let handlers = Object::new(ctx.clone())
                .map_err(|e| format_js_error(&ctx, e, &interrupt))?;
            let timers = Object::new(ctx.clone())
                .map_err(|e| format_js_error(&ctx, e, &interrupt))?;
            let modules = Object::new(ctx.clone())
                .map_err(|e| format_js_error(&ctx, e, &interrupt))?;
            let pcm_buf = build_pcm_buffer_object(&ctx, &pcm_slot)
                .map_err(|e| format_js_error(&ctx, e, &interrupt))?;

            reg.set("handlers", handlers)
                .map_err(|e| format_js_error(&ctx, e, &interrupt))?;
            reg.set("timers", timers)
                .map_err(|e| format_js_error(&ctx, e, &interrupt))?;
            reg.set("modules", modules)
                .map_err(|e| format_js_error(&ctx, e, &interrupt))?;
            reg.set("pcm_buf", pcm_buf)
                .map_err(|e| format_js_error(&ctx, e, &interrupt))?;

            ctx.store_userdata(PluginRegistry(reg))
                .map_err(|e| format!("failed to store plugin registry: {e}"))?;

            install_univox_api(&ctx, &shared, &interrupt)
                .map_err(|e| format!("failed to install univox api: {}", format_js_error(&ctx, e, &interrupt)))?;

            shared.lock().loading_stack.push(entry_rel_norm.clone());
            let _stack_guard = LoadingStackGuard {
                shared: Arc::clone(&shared),
            };

            interrupt.arm(EVENT_MAX_TICKS, EVENT_TIMEOUT_MS);
            let mut opts = EvalOptions::default();
            opts.global = true;
            opts.strict = true;
            opts.filename = Some(format!("@{id}/{entry_rel_norm}"));
            ctx.eval_with_options::<Value<'_>, _>(source, opts)
                .catch(&ctx)
                .map_err(|e| format!("js load error: {}", format_caught_error(&ctx, e, &interrupt)))?;
            drain_microtasks(&ctx, &interrupt)?;
            Ok(())
        });

        init_res?;

        Ok(Self {
            context,
            runtime,
            shared,
            interrupt,
            pcm_slot,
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
        self.interrupt.arm(EVENT_MAX_TICKS, EVENT_TIMEOUT_MS);
        self.context.with(|ctx| {
            let reg = get_registry(&ctx)?;
            let handlers: Object<'_> = reg
                .get("handlers")
                .map_err(|e| format_js_error(&ctx, e, &self.interrupt))?;
            let maybe_list: Option<Array<'_>> = handlers
                .get(event_name)
                .map_err(|e| format_js_error(&ctx, e, &self.interrupt))?;
            let Some(list) = maybe_list else {
                return Ok(false);
            };
            if list.is_empty() {
                return Ok(false);
            }

            let arg = json_to_js(&ctx, &payload)
                .map_err(|e| format!("payload encode error: {}", format_js_error(&ctx, e, &self.interrupt)))?;

            let mut handled = false;
            let len = list.len();
            for idx in 0..len {
                let func: Option<Function<'_>> = list
                    .get(idx)
                    .map_err(|e| format_js_error(&ctx, e, &self.interrupt))?;
                if let Some(func) = func {
                    let res: Value<'_> = func
                        .call((arg.clone(),))
                        .catch(&ctx)
                        .map_err(|e| format!("on('{event_name}') error: {}", format_caught_error(&ctx, e, &self.interrupt)))?;
                    if res.as_bool() == Some(true) {
                        handled = true;
                    }
                }
            }
            drain_microtasks(&ctx, &self.interrupt)?;
            Ok(handled)
        })
    }

    pub fn call_timer(&self, timer_id: u64) -> Result<(), String> {
        self.interrupt.arm(EVENT_MAX_TICKS, EVENT_TIMEOUT_MS);
        self.shared.lock().active_timers.remove(&timer_id);
        let key = timer_id.to_string();
        self.context.with(|ctx| {
            let reg = get_registry(&ctx)?;
            let timers: Object<'_> = reg
                .get("timers")
                .map_err(|e| format_js_error(&ctx, e, &self.interrupt))?;
            let maybe_func: Option<Function<'_>> = timers
                .get(key.as_str())
                .map_err(|e| format_js_error(&ctx, e, &self.interrupt))?;
            let _ = timers.remove(key.as_str());
            if let Some(func) = maybe_func {
                func.call::<_, ()>(())
                    .catch(&ctx)
                    .map_err(|e| format!("timer callback error: {}", format_caught_error(&ctx, e, &self.interrupt)))?;
                drain_microtasks(&ctx, &self.interrupt)?;
            }
            Ok(())
        })
    }

    pub fn run_mic_pcm(&mut self, frame: &mut [f32; FRAME]) -> Result<(), String> {
        if self.fault_disabled {
            return Ok(());
        }
        self.interrupt.arm(PCM_MAX_TICKS, PCM_TIMEOUT_MS);
        *self.pcm_slot.lock() = Some(*frame);

        let res: Result<(), String> = self.context.with(|ctx| {
            let reg = get_registry(&ctx)?;
            let handlers: Object<'_> = reg
                .get("handlers")
                .map_err(|e| format_js_error(&ctx, e, &self.interrupt))?;
            let maybe_list: Option<Array<'_>> = handlers
                .get("mic_pcm")
                .map_err(|e| format_js_error(&ctx, e, &self.interrupt))?;
            let Some(list) = maybe_list else {
                return Ok(());
            };
            let len = list.len();
            if len == 0 {
                return Ok(());
            }
            let pcm_buf: Object<'_> = reg
                .get("pcm_buf")
                .map_err(|e| format_js_error(&ctx, e, &self.interrupt))?;
            for idx in 0..len {
                let func: Option<Function<'_>> = list
                    .get(idx)
                    .map_err(|e| format_js_error(&ctx, e, &self.interrupt))?;
                if let Some(func) = func {
                    func.call::<_, ()>((pcm_buf.clone(),))
                        .catch(&ctx)
                        .map_err(|e| format!("mic_pcm error: {}", format_caught_error(&ctx, e, &self.interrupt)))?;
                }
            }
            Ok(())
        });

        let updated = self.pcm_slot.lock().take();
        if res.is_ok() {
            if let Some(buf) = updated {
                *frame = buf;
            }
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
    let clean = sanitize_relative_path(rel)?;
    Ok(plugin_dir.join(clean))
}

fn sanitize_relative_path(rel: &str) -> Result<PathBuf, String> {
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
    if clean.as_os_str().is_empty() {
        return Err("empty path".to_string());
    }
    Ok(clean)
}

fn normalize_rel_cache_key(rel: &str) -> Result<String, String> {
    let clean = sanitize_relative_path(rel)?;
    Ok(clean
        .components()
        .map(|c| c.as_os_str().to_string_lossy().into_owned())
        .collect::<Vec<_>>()
        .join("/"))
}

fn resolve_require_rel_path(current_module: Option<&str>, req: &str) -> Result<String, String> {
    let norm = req.replace('\\', "/");
    let trimmed = norm.trim();
    if trimmed.is_empty() {
        return Err("empty module path".to_string());
    }
    if Path::new(trimmed).is_absolute() || trimmed.starts_with('/') || trimmed.contains(':') {
        return Err(format!("absolute path not allowed: {req}"));
    }

    let mut segments: Vec<String> = Vec::new();
    if trimmed.starts_with("./") || trimmed.starts_with("../") {
        if let Some(cur) = current_module {
            let mut parts: Vec<&str> = cur.split('/').collect();
            if !parts.is_empty() {
                parts.pop();
            }
            for p in parts {
                if !p.is_empty() {
                    segments.push(p.to_string());
                }
            }
        }
    }

    for seg in trimmed.split('/') {
        match seg {
            "" | "." => {}
            ".." => {
                if segments.pop().is_none() {
                    return Err(format!("path escapes plugin directory: {req}"));
                }
            }
            other => segments.push(other.to_string()),
        }
    }

    if segments.is_empty() {
        return Err("empty module path".to_string());
    }

    let last = segments.last_mut().expect("non-empty segments");
    if let Some(dot) = last.rfind('.') {
        let ext = &last[dot..];
        if !ext.eq_ignore_ascii_case(".js") {
            return Err(format!("require only allows .js files: {req}"));
        }
    } else {
        last.push_str(".js");
    }

    Ok(segments.join("/"))
}

fn get_registry<'js>(ctx: &Ctx<'js>) -> Result<Object<'js>, String> {
    let guard = ctx
        .userdata::<PluginRegistry<'js>>()
        .ok_or_else(|| "plugin registry unavailable".to_string())?;
    Ok(guard.0.clone())
}

fn format_js_value<'js>(ctx: &Ctx<'js>, val: &Value<'js>) -> String {
    if let Some(obj) = val.as_object() {
        if let Some(exc) = Exception::from_object(obj.clone()) {
            let msg = exc.message().unwrap_or_default();
            let stack = exc.stack().unwrap_or_default();
            if !stack.is_empty() {
                return if msg.is_empty() {
                    stack
                } else {
                    format!("{msg}\n{stack}")
                };
            }
            if !msg.is_empty() {
                return msg;
            }
        }
    }
    if let Ok(Some(js_str)) = val.clone().try_into_string().map(Some).or_else(|_| {
        ctx.globals()
            .get::<_, Function<'_>>("String")
            .and_then(|f| f.call::<_, rquickjs::String<'_>>((val.clone(),)))
            .map(Some)
    }) {
        if let Ok(s) = js_str.to_string() {
            return s;
        }
    }
    format!("{val:?}")
}

fn format_caught_error<'js>(
    ctx: &Ctx<'js>,
    err: CaughtError<'js>,
    interrupt: &InterruptState,
) -> String {
    if interrupt.triggered.load(Ordering::Acquire) {
        return "execution budget exceeded (interrupted)".to_string();
    }
    match err {
        CaughtError::Exception(exc) => {
            let msg = exc.message().unwrap_or_default();
            let stack = exc.stack().unwrap_or_default();
            if !stack.is_empty() {
                if msg.is_empty() {
                    stack
                } else {
                    format!("{msg}\n{stack}")
                }
            } else if !msg.is_empty() {
                msg
            } else {
                "Error".to_string()
            }
        }
        CaughtError::Value(val) => format_js_value(ctx, &val),
        CaughtError::Error(JsError::Allocation) => "out of memory".to_string(),
        CaughtError::Error(other) => format!("{other}"),
    }
}

fn format_js_error<'js>(
    ctx: &Ctx<'js>,
    err: JsError,
    interrupt: &InterruptState,
) -> String {
    if interrupt.triggered.load(Ordering::Acquire) {
        return "execution budget exceeded (interrupted)".to_string();
    }
    match err {
        JsError::Allocation => "out of memory".to_string(),
        JsError::Exception => {
            let val = ctx.catch();
            format_js_value(ctx, &val)
        }
        other => format!("{other}"),
    }
}

fn drain_microtasks<'js>(ctx: &Ctx<'js>, interrupt: &InterruptState) -> Result<(), String> {
    if let Err(job_err) = ctx.drain_jobs() {
        if interrupt.triggered.load(Ordering::Acquire) {
            return Err("execution budget exceeded (interrupted)".to_string());
        }
        let detail = match job_err.into_value(ctx) {
            Ok(val) => format_js_value(ctx, &val),
            Err(e) => format!("{e}"),
        };
        return Err(format!("microtask error: {detail}"));
    }
    Ok(())
}

fn json_to_js<'js>(ctx: &Ctx<'js>, val: &serde_json::Value) -> rquickjs::Result<Value<'js>> {
    let encoded = serde_json::to_string(val).map_err(|e| {
        JsError::IntoJs {
            from: "serde_json::Value",
            to: "JSValue",
            message: Some(e.to_string()),
        }
    })?;
    ctx.json_parse(encoded)
}

fn js_to_json<'js>(ctx: &Ctx<'js>, val: Value<'js>) -> Result<serde_json::Value, String> {
    let Some(json_str) = ctx
        .json_stringify(val)
        .map_err(|e| format!("json stringify failed: {e}"))?
    else {
        return Err("value is not JSON-serializable".to_string());
    };
    let s = json_str
        .to_string()
        .map_err(|e| format!("utf8 error: {e}"))?;
    serde_json::from_str(&s).map_err(|e| format!("json parse error: {e}"))
}

fn make_result_obj<'js>(
    ctx: &Ctx<'js>,
    ok: bool,
    error: Option<&str>,
) -> rquickjs::Result<Object<'js>> {
    let obj = Object::new(ctx.clone())?;
    obj.set("ok", ok)?;
    match error {
        Some(err) => obj.set("error", err)?,
        None => obj.set("error", Value::new_null(ctx.clone()))?,
    }
    Ok(obj)
}

fn build_pcm_buffer_object<'js>(
    ctx: &Ctx<'js>,
    pcm_slot: &Arc<Mutex<Option<[f32; FRAME]>>>,
) -> rquickjs::Result<Object<'js>> {
    let buf = Object::new(ctx.clone())?;

    {
        let slot = Arc::clone(pcm_slot);
        buf.set(
            "len",
            Function::new(ctx.clone(), move |ctx: Ctx<'js>| -> rquickjs::Result<usize> {
                let guard = slot.lock();
                if guard.is_none() {
                    return Err(Exception::throw_message(
                        &ctx,
                        "PcmBuffer is only valid during mic_pcm callback",
                    ));
                }
                Ok(FRAME)
            })?,
        )?;
    }

    {
        let slot = Arc::clone(pcm_slot);
        buf.set(
            "get",
            Function::new(ctx.clone(), move |ctx: Ctx<'js>, idx: i32| -> rquickjs::Result<f64> {
                let guard = slot.lock();
                let Some(samples) = guard.as_ref() else {
                    return Err(Exception::throw_message(
                        &ctx,
                        "PcmBuffer is only valid during mic_pcm callback",
                    ));
                };
                if idx < 0 || (idx as usize) >= FRAME {
                    return Err(Exception::throw_message(
                        &ctx,
                        &format!("pcm index {idx} out of bounds (0..{FRAME})"),
                    ));
                }
                Ok(samples[idx as usize] as f64)
            })?,
        )?;
    }

    {
        let slot = Arc::clone(pcm_slot);
        buf.set(
            "set",
            Function::new(ctx.clone(), move |ctx: Ctx<'js>, idx: i32, val: f64| -> rquickjs::Result<()> {
                let mut guard = slot.lock();
                let Some(samples) = guard.as_mut() else {
                    return Err(Exception::throw_message(
                        &ctx,
                        "PcmBuffer is only valid during mic_pcm callback",
                    ));
                };
                if idx < 0 || (idx as usize) >= FRAME {
                    return Err(Exception::throw_message(
                        &ctx,
                        &format!("pcm index {idx} out of bounds (0..{FRAME})"),
                    ));
                }
                samples[idx as usize] = if val.is_finite() { val as f32 } else { 0.0 };
                Ok(())
            })?,
        )?;
    }

    {
        let slot = Arc::clone(pcm_slot);
        buf.set(
            "rms",
            Function::new(ctx.clone(), move |ctx: Ctx<'js>| -> rquickjs::Result<f64> {
                let guard = slot.lock();
                let Some(samples) = guard.as_ref() else {
                    return Err(Exception::throw_message(
                        &ctx,
                        "PcmBuffer is only valid during mic_pcm callback",
                    ));
                };
                let sum: f64 = samples.iter().map(|&s| (s as f64) * (s as f64)).sum();
                Ok((sum / FRAME as f64).sqrt())
            })?,
        )?;
    }

    {
        let slot = Arc::clone(pcm_slot);
        buf.set(
            "scale",
            Function::new(ctx.clone(), move |ctx: Ctx<'js>, gain: f64| -> rquickjs::Result<()> {
                let mut guard = slot.lock();
                let Some(samples) = guard.as_mut() else {
                    return Err(Exception::throw_message(
                        &ctx,
                        "PcmBuffer is only valid during mic_pcm callback",
                    ));
                };
                let g = if gain.is_finite() {
                    gain.clamp(-16.0, 16.0) as f32
                } else {
                    1.0
                };
                for s in samples.iter_mut() {
                    *s *= g;
                }
                Ok(())
            })?,
        )?;
    }

    {
        let slot = Arc::clone(pcm_slot);
        buf.set(
            "clamp",
            Function::new(ctx.clone(), move |ctx: Ctx<'js>, lo: f64, hi: f64| -> rquickjs::Result<()> {
                let mut guard = slot.lock();
                let Some(samples) = guard.as_mut() else {
                    return Err(Exception::throw_message(
                        &ctx,
                        "PcmBuffer is only valid during mic_pcm callback",
                    ));
                };
                let lo_f = if lo.is_finite() { lo as f32 } else { -1.0 };
                let hi_f = if hi.is_finite() { hi as f32 } else { 1.0 };
                let (a, b) = if lo_f <= hi_f { (lo_f, hi_f) } else { (hi_f, lo_f) };
                for s in samples.iter_mut() {
                    *s = if s.is_finite() { s.clamp(a, b) } else { 0.0 };
                }
                Ok(())
            })?,
        )?;
    }

    Ok(buf)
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

fn send_chat_msg(
    shared: &Arc<Mutex<SharedPluginState>>,
    mode: u8,
    target_cid: u64,
    msg: String,
) -> (bool, Option<&'static str>) {
    {
        let mut guard = shared.lock();
        if !guard.has_perm("chat.send") {
            return (false, Some("permission_denied"));
        }
        if !check_rate_limit(&mut guard.chat_timestamps, CHAT_RATE_LIMIT_PER_SEC) {
            return (false, Some("rate_limited"));
        }
    }
    if !STATE.lock().connected {
        return (false, Some("not_connected"));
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
                (false, Some("not_connected"))
            } else {
                (true, None)
            }
        }
        None => (false, Some("not_connected")),
    }
}

fn install_univox_api<'js>(
    ctx: &Ctx<'js>,
    shared: &Arc<Mutex<SharedPluginState>>,
    interrupt: &Arc<InterruptState>,
) -> rquickjs::Result<()> {
    let univox = Object::new(ctx.clone())?;

    // univox.plugin
    {
        let s = shared.lock();
        let meta = Object::new(ctx.clone())?;
        meta.set("id", s.id.as_str())?;
        meta.set("version", s.version.as_str())?;
        univox.set("plugin", meta)?;
    }

    // univox.log(level, msg)
    {
        let s = Arc::clone(shared);
        univox.set(
            "log",
            Function::new(ctx.clone(), move |level: String, msg: String| {
                let id = s.lock().id.clone();
                push_log(&id, &level, &msg);
            })?,
        )?;
    }

    // univox.config
    {
        let cfg = Object::new(ctx.clone())?;
        let s1 = Arc::clone(shared);
        cfg.set(
            "get",
            Function::new(ctx.clone(), move |ctx: Ctx<'js>, key: String| -> rquickjs::Result<Value<'js>> {
                let val = s1
                    .lock()
                    .config
                    .get(&key)
                    .cloned()
                    .unwrap_or(serde_json::Value::Null);
                json_to_js(&ctx, &val)
            })?,
        )?;
        let s2 = Arc::clone(shared);
        cfg.set(
            "all",
            Function::new(ctx.clone(), move |ctx: Ctx<'js>| -> rquickjs::Result<Value<'js>> {
                let val = s2.lock().config.clone();
                json_to_js(&ctx, &val)
            })?,
        )?;
        univox.set("config", cfg)?;
    }

    // univox.on(event, fn)
    {
        let s = Arc::clone(shared);
        univox.set(
            "on",
            Function::new(
                ctx.clone(),
                move |ctx: Ctx<'js>, event: String, func: Function<'js>| -> rquickjs::Result<()> {
                    if event == "mic_pcm" {
                        let mut guard = s.lock();
                        if !guard.has_perm("audio.dsp") {
                            return Err(Exception::throw_message(
                                &ctx,
                                "permission_denied: audio.dsp required for mic_pcm",
                            ));
                        }
                        if !guard.has_mic_pcm {
                            guard.has_mic_pcm = true;
                            crate::plugin::mark_mic_pcm_dirty();
                        }
                    }
                    let reg = get_registry(&ctx)
                        .map_err(|msg| Exception::throw_message(&ctx, &msg))?;
                    let handlers: Object<'js> = reg.get("handlers")?;
                    let maybe_arr: Option<Array<'js>> = handlers.get(event.as_str())?;
                    let arr = match maybe_arr {
                        Some(a) => a,
                        None => {
                            let a = Array::new(ctx.clone())?;
                            handlers.set(event.as_str(), a.clone())?;
                            a
                        }
                    };
                    let idx = arr.len();
                    arr.set(idx, func)?;
                    Ok(())
                },
            )?,
        )?;
    }

    // univox.state
    {
        let st = Object::new(ctx.clone())?;
        st.set(
            "connected",
            Function::new(ctx.clone(), || STATE.lock().connected)?,
        )?;
        st.set(
            "protocol",
            Function::new(ctx.clone(), || STATE.lock().active_protocol.clone())?,
        )?;
        st.set(
            "capabilities",
            Function::new(ctx.clone(), |ctx: Ctx<'js>| -> rquickjs::Result<Value<'js>> {
                let proto = STATE.lock().active_protocol.clone();
                let caps: Vec<&str> = protocol_capabilities(&proto).to_vec();
                json_to_js(&ctx, &serde_json::json!(caps))
            })?,
        )?;
        st.set(
            "has_capability",
            Function::new(ctx.clone(), |cap: String| {
                let proto = STATE.lock().active_protocol.clone();
                protocol_capabilities(&proto).contains(&cap.as_str())
            })?,
        )?;
        st.set(
            "server_name",
            Function::new(ctx.clone(), || STATE.lock().server_name.clone())?,
        )?;
        st.set(
            "own_client_id",
            Function::new(ctx.clone(), || STATE.lock().own_client_id)?,
        )?;
        st.set(
            "own_channel_id",
            Function::new(ctx.clone(), || {
                let s = STATE.lock();
                s.clients
                    .iter()
                    .find(|c| c.id == s.own_client_id)
                    .map(|c| c.channel_id)
                    .unwrap_or(0)
            })?,
        )?;
        st.set(
            "channels",
            Function::new(ctx.clone(), |ctx: Ctx<'js>| -> rquickjs::Result<Value<'js>> {
                let channels = STATE.lock().channels.clone();
                let val = serde_json::to_value(&channels).map_err(|e| {
                    Exception::throw_message(&ctx, &format!("channels serialize error: {e}"))
                })?;
                json_to_js(&ctx, &val)
            })?,
        )?;
        st.set(
            "clients",
            Function::new(ctx.clone(), |ctx: Ctx<'js>| -> rquickjs::Result<Value<'js>> {
                let clients = STATE.lock().clients.clone();
                let val = serde_json::to_value(&clients).map_err(|e| {
                    Exception::throw_message(&ctx, &format!("clients serialize error: {e}"))
                })?;
                json_to_js(&ctx, &val)
            })?,
        )?;
        univox.set("state", st)?;
    }

    // univox.chat
    {
        let chat = Object::new(ctx.clone())?;

        let s_ch = Arc::clone(shared);
        chat.set(
            "send_channel",
            Function::new(ctx.clone(), move |ctx: Ctx<'js>, msg: String| -> rquickjs::Result<Object<'js>> {
                {
                    let mut guard = s_ch.lock();
                    if !guard.has_perm("chat.send") {
                        return make_result_obj(&ctx, false, Some("permission_denied"));
                    }
                    if !check_rate_limit(&mut guard.chat_timestamps, CHAT_RATE_LIMIT_PER_SEC) {
                        return make_result_obj(&ctx, false, Some("rate_limited"));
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
                    return make_result_obj(&ctx, false, Some("not_connected"));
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
                        return make_result_obj(&ctx, true, None);
                    }
                }
                make_result_obj(&ctx, false, Some("not_connected"))
            })?,
        )?;

        let s_srv = Arc::clone(shared);
        chat.set(
            "send_server",
            Function::new(ctx.clone(), move |ctx: Ctx<'js>, msg: String| -> rquickjs::Result<Object<'js>> {
                let (ok, err) = send_chat_msg(&s_srv, 3, 0, msg);
                make_result_obj(&ctx, ok, err)
            })?,
        )?;

        let s_pm = Arc::clone(shared);
        chat.set(
            "send_private",
            Function::new(ctx.clone(), move |ctx: Ctx<'js>, clid: u64, msg: String| -> rquickjs::Result<Object<'js>> {
                let (ok, err) = send_chat_msg(&s_pm, 1, clid, msg);
                make_result_obj(&ctx, ok, err)
            })?,
        )?;

        let s_sys = Arc::clone(shared);
        chat.set(
            "system_message",
            Function::new(ctx.clone(), move |ctx: Ctx<'js>, conversation: String, msg: String| -> rquickjs::Result<Object<'js>> {
                let id = {
                    let guard = s_sys.lock();
                    if !guard.has_perm("chat.send") && !guard.has_perm("commands") {
                        return make_result_obj(&ctx, false, Some("permission_denied"));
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
                make_result_obj(&ctx, true, None)
            })?,
        )?;

        univox.set("chat", chat)?;
    }

    // univox.client
    {
        let client = Object::new(ctx.clone())?;

        let s_poke = Arc::clone(shared);
        client.set(
            "poke",
            Function::new(ctx.clone(), move |ctx: Ctx<'js>, clid: u16, msg: String| -> rquickjs::Result<Object<'js>> {
                if !s_poke.lock().has_perm("moderation") {
                    return make_result_obj(&ctx, false, Some("permission_denied"));
                }
                if !STATE.lock().connected {
                    return make_result_obj(&ctx, false, Some("not_connected"));
                }
                let proto = STATE.lock().active_protocol.clone();
                if !protocol_capabilities(&proto).contains(&"poke") {
                    return make_result_obj(&ctx, false, Some("unsupported_by_protocol"));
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
                        return make_result_obj(&ctx, true, None);
                    }
                }
                make_result_obj(&ctx, false, Some("not_connected"))
            })?,
        )?;

        let s_move = Arc::clone(shared);
        client.set(
            "move",
            Function::new(ctx.clone(), move |ctx: Ctx<'js>, clid: u16, cid: u64| -> rquickjs::Result<Object<'js>> {
                if !s_move.lock().has_perm("moderation") {
                    return make_result_obj(&ctx, false, Some("permission_denied"));
                }
                if !STATE.lock().connected {
                    return make_result_obj(&ctx, false, Some("not_connected"));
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
                        return make_result_obj(&ctx, true, None);
                    }
                }
                make_result_obj(&ctx, false, Some("not_connected"))
            })?,
        )?;

        let s_kick = Arc::clone(shared);
        client.set(
            "kick",
            Function::new(
                ctx.clone(),
                move |ctx: Ctx<'js>, clid: u16, from_server: bool, reason: String| -> rquickjs::Result<Object<'js>> {
                    if !s_kick.lock().has_perm("moderation") {
                        return make_result_obj(&ctx, false, Some("permission_denied"));
                    }
                    if !STATE.lock().connected {
                        return make_result_obj(&ctx, false, Some("not_connected"));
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
                            return make_result_obj(&ctx, true, None);
                        }
                    }
                    make_result_obj(&ctx, false, Some("not_connected"))
                },
            )?,
        )?;

        let s_vol = Arc::clone(shared);
        client.set(
            "set_volume",
            Function::new(ctx.clone(), move |ctx: Ctx<'js>, clid: u16, db: f32| -> rquickjs::Result<Object<'js>> {
                if !s_vol.lock().has_perm("audio.dsp") {
                    return make_result_obj(&ctx, false, Some("permission_denied"));
                }
                crate::api::ts_set_client_volume(clid, db);
                make_result_obj(&ctx, true, None)
            })?,
        )?;

        let s_pos = Arc::clone(shared);
        client.set(
            "set_position",
            Function::new(
                ctx.clone(),
                move |ctx: Ctx<'js>, clid: u16, x: f32, y: f32, enabled: bool| -> rquickjs::Result<Object<'js>> {
                    if !s_pos.lock().has_perm("audio.dsp") {
                        return make_result_obj(&ctx, false, Some("permission_denied"));
                    }
                    crate::api::ts_set_client_position(clid, x, y, if enabled { 1 } else { 0 });
                    make_result_obj(&ctx, true, None)
                },
            )?,
        )?;

        univox.set("client", client)?;
    }

    // univox.notify / univox.toast
    {
        let s_n = Arc::clone(shared);
        univox.set(
            "notify",
            Function::new(ctx.clone(), move |ctx: Ctx<'js>, title: String, body: String| -> rquickjs::Result<Object<'js>> {
                let id = {
                    let mut guard = s_n.lock();
                    if !guard.has_perm("notifications") {
                        return make_result_obj(&ctx, false, Some("permission_denied"));
                    }
                    if !check_rate_limit(&mut guard.notify_timestamps, NOTIFY_RATE_LIMIT_PER_SEC) {
                        return make_result_obj(&ctx, false, Some("rate_limited"));
                    }
                    guard.id.clone()
                };
                crate::emit_event(crate::TsEvent::PluginHostCall {
                    plugin_id: id,
                    action: "notify".to_string(),
                    payload: serde_json::json!({ "title": title, "body": body }),
                });
                make_result_obj(&ctx, true, None)
            })?,
        )?;

        let s_t = Arc::clone(shared);
        univox.set(
            "toast",
            Function::new(ctx.clone(), move |ctx: Ctx<'js>, msg: String| -> rquickjs::Result<Object<'js>> {
                let id = {
                    let mut guard = s_t.lock();
                    if !guard.has_perm("notifications") {
                        return make_result_obj(&ctx, false, Some("permission_denied"));
                    }
                    if !check_rate_limit(&mut guard.notify_timestamps, NOTIFY_RATE_LIMIT_PER_SEC) {
                        return make_result_obj(&ctx, false, Some("rate_limited"));
                    }
                    guard.id.clone()
                };
                crate::emit_event(crate::TsEvent::PluginHostCall {
                    plugin_id: id,
                    action: "toast".to_string(),
                    payload: serde_json::json!({ "message": msg }),
                });
                make_result_obj(&ctx, true, None)
            })?,
        )?;
    }

    // univox.audio
    {
        let audio = Object::new(ctx.clone())?;

        let s_inj = Arc::clone(shared);
        audio.set(
            "inject_wav",
            Function::new(
                ctx.clone(),
                move |ctx: Ctx<'js>, rel_path: String, opts: Opt<Option<Object<'js>>>| -> rquickjs::Result<Object<'js>> {
                    let dir = {
                        let guard = s_inj.lock();
                        if !guard.has_perm("audio.inject") {
                            return make_result_obj(&ctx, false, Some("permission_denied"));
                        }
                        guard.dir.clone()
                    };
                    if !STATE.lock().connected {
                        return make_result_obj(&ctx, false, Some("not_connected"));
                    }
                    let mut local_echo = true;
                    let mut gain = 1.0_f32;
                    let mut interrupt_flag = false;
                    if let Some(Some(opts_obj)) = opts.0 {
                        if let Ok(Some(v)) = opts_obj.get::<_, Option<bool>>("local_echo") {
                            local_echo = v;
                        }
                        if let Ok(Some(v)) = opts_obj.get::<_, Option<f32>>("gain") {
                            gain = v;
                        }
                        if let Ok(Some(v)) = opts_obj.get::<_, Option<bool>>("interrupt") {
                            interrupt_flag = v;
                        }
                    }
                    if !interrupt_flag && ENTRY_SOUND_PLAYING.load(Ordering::Relaxed) {
                        return make_result_obj(&ctx, false, Some("already_playing"));
                    }
                    let path = match resolve_plugin_path(&dir, &rel_path) {
                        Ok(p) => p,
                        Err(e) => return make_result_obj(&ctx, false, Some(&e)),
                    };
                    let bytes = match std::fs::read(&path) {
                        Ok(b) => b,
                        Err(e) => return make_result_obj(&ctx, false, Some(&format!("read failed: {e}"))),
                    };
                    let samples = match crate::parse_wav_pcm(&bytes) {
                        Ok(s) => s,
                        Err(e) => return make_result_obj(&ctx, false, Some(&format!("decode failed: {e}"))),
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
                                    interrupt: interrupt_flag,
                                })
                                .is_err()
                            {
                                make_result_obj(&ctx, false, Some("not_connected"))
                            } else {
                                make_result_obj(&ctx, true, None)
                            }
                        }
                        None => make_result_obj(&ctx, false, Some("not_connected")),
                    }
                },
            )?,
        )?;

        let s_stop = Arc::clone(shared);
        audio.set(
            "stop_inject",
            Function::new(ctx.clone(), move |ctx: Ctx<'js>| -> rquickjs::Result<Object<'js>> {
                if !s_stop.lock().has_perm("audio.inject") {
                    return make_result_obj(&ctx, false, Some("permission_denied"));
                }
                AUDIO_INJECT_GEN.fetch_add(1, Ordering::SeqCst);
                ENTRY_SOUND_PLAYING.store(false, Ordering::Relaxed);
                if let Some(tx) = COMMAND_TX.lock().clone() {
                    let _ = tx.send(crate::Command::StopInjectAudio);
                }
                make_result_obj(&ctx, true, None)
            })?,
        )?;

        let s_sfx = Arc::clone(shared);
        audio.set(
            "play_local_wav",
            Function::new(
                ctx.clone(),
                move |ctx: Ctx<'js>, rel_path: String, gain: Opt<Option<f32>>| -> rquickjs::Result<Object<'js>> {
                    let dir = {
                        let guard = s_sfx.lock();
                        if !guard.has_perm("audio.sfx") {
                            return make_result_obj(&ctx, false, Some("permission_denied"));
                        }
                        guard.dir.clone()
                    };
                    let path = match resolve_plugin_path(&dir, &rel_path) {
                        Ok(p) => p,
                        Err(e) => return make_result_obj(&ctx, false, Some(&e)),
                    };
                    let bytes = match std::fs::read(&path) {
                        Ok(b) => b,
                        Err(e) => return make_result_obj(&ctx, false, Some(&format!("read failed: {e}"))),
                    };
                    let samples = match crate::parse_wav_pcm(&bytes) {
                        Ok(s) => s,
                        Err(e) => return make_result_obj(&ctx, false, Some(&format!("decode failed: {e}"))),
                    };
                    let g = gain.0.flatten().unwrap_or(1.0);
                    let rc = crate::api::play_plugin_local_wav_pcm(samples, g);
                    if rc == 0 {
                        make_result_obj(&ctx, true, None)
                    } else {
                        make_result_obj(&ctx, false, Some(&format!("sfx error {rc}")))
                    }
                },
            )?,
        )?;

        let make_set_dsp = |target: DspTarget| {
            let s = Arc::clone(shared);
            move |ctx: Ctx<'js>, nodes_val: Value<'js>| -> rquickjs::Result<Object<'js>> {
                let id = {
                    let guard = s.lock();
                    if !guard.has_perm("audio.dsp") {
                        return make_result_obj(&ctx, false, Some("permission_denied"));
                    }
                    guard.id.clone()
                };
                let json_val = match js_to_json(&ctx, nodes_val) {
                    Ok(v) => v,
                    Err(e) => return make_result_obj(&ctx, false, Some(&format!("invalid dsp nodes: {e}"))),
                };
                let nodes: Vec<DspNodeConfig> = match serde_json::from_value(json_val) {
                    Ok(n) => n,
                    Err(e) => return make_result_obj(&ctx, false, Some(&format!("invalid dsp nodes: {e}"))),
                };
                dsp::set_plugin_dsp(&id, target, nodes);
                make_result_obj(&ctx, true, None)
            }
        };

        audio.set("set_mic_dsp", Function::new(ctx.clone(), make_set_dsp(DspTarget::Mic))?)?;
        audio.set(
            "set_playback_dsp",
            Function::new(ctx.clone(), make_set_dsp(DspTarget::Playback))?,
        )?;

        let s_cmic = Arc::clone(shared);
        audio.set(
            "clear_mic_dsp",
            Function::new(ctx.clone(), move |ctx: Ctx<'js>| -> rquickjs::Result<Object<'js>> {
                let id = {
                    let guard = s_cmic.lock();
                    if !guard.has_perm("audio.dsp") {
                        return make_result_obj(&ctx, false, Some("permission_denied"));
                    }
                    guard.id.clone()
                };
                dsp::set_plugin_dsp(&id, DspTarget::Mic, Vec::new());
                make_result_obj(&ctx, true, None)
            })?,
        )?;

        let s_cout = Arc::clone(shared);
        audio.set(
            "clear_playback_dsp",
            Function::new(ctx.clone(), move |ctx: Ctx<'js>| -> rquickjs::Result<Object<'js>> {
                let id = {
                    let guard = s_cout.lock();
                    if !guard.has_perm("audio.dsp") {
                        return make_result_obj(&ctx, false, Some("permission_denied"));
                    }
                    guard.id.clone()
                };
                dsp::set_plugin_dsp(&id, DspTarget::Playback, Vec::new());
                make_result_obj(&ctx, true, None)
            })?,
        )?;

        audio.set(
            "playback_rms",
            Function::new(ctx.clone(), |ctx: Ctx<'js>| -> rquickjs::Result<Object<'js>> {
                let (l, r) = dsp::read_playback_rms();
                let obj = Object::new(ctx)?;
                obj.set("left", l)?;
                obj.set("right", r)?;
                Ok(obj)
            })?,
        )?;

        univox.set("audio", audio)?;
    }

    // univox.timer
    {
        let timer = Object::new(ctx.clone())?;

        let s_after = Arc::clone(shared);
        timer.set(
            "after",
            Function::new(
                ctx.clone(),
                move |ctx: Ctx<'js>, ms: f64, func: Function<'js>| -> rquickjs::Result<u64> {
                    let ms_u64 = if ms.is_finite() && ms >= 0.0 {
                        (ms as u64).clamp(10, 3_600_000)
                    } else {
                        10
                    };
                    let (plugin_id, plugin_gen) = {
                        let guard = s_after.lock();
                        if guard.active_timers.len() >= MAX_TIMERS_PER_PLUGIN {
                            return Err(Exception::throw_message(&ctx, "too_many_timers"));
                        }
                        (guard.id.clone(), guard.generation)
                    };
                    let timer_id = NEXT_TIMER_ID.fetch_add(1, Ordering::Relaxed);
                    let reg = get_registry(&ctx)
                        .map_err(|msg| Exception::throw_message(&ctx, &msg))?;
                    let timers: Object<'js> = reg.get("timers")?;
                    let key = timer_id.to_string();
                    timers.set(key.as_str(), func)?;

                    let conn_gen = CONNECTION_GENERATION.load(Ordering::SeqCst);
                    let handle = RUNTIME
                        .spawn(async move {
                            tokio::time::sleep(Duration::from_millis(ms_u64)).await;
                            let _ = conn_gen;
                            enqueue_timer_fired(plugin_id, plugin_gen, timer_id);
                        })
                        .abort_handle();
                    s_after.lock().active_timers.insert(timer_id, handle);
                    Ok(timer_id)
                },
            )?,
        )?;

        let s_cancel = Arc::clone(shared);
        timer.set(
            "cancel",
            Function::new(ctx.clone(), move |ctx: Ctx<'js>, timer_id: f64| -> rquickjs::Result<bool> {
                if !timer_id.is_finite() || timer_id < 0.0 {
                    return Ok(false);
                }
                let id_u64 = timer_id as u64;
                let removed = s_cancel.lock().active_timers.remove(&id_u64);
                if let Ok(reg) = get_registry(&ctx) {
                    if let Ok(timers) = reg.get::<_, Object<'js>>("timers") {
                        let key = id_u64.to_string();
                        let _ = timers.remove(key.as_str());
                    }
                }
                if let Some(handle) = removed {
                    handle.abort();
                    Ok(true)
                } else {
                    Ok(false)
                }
            })?,
        )?;

        univox.set("timer", timer)?;
    }

    // univox.require(relPath)
    {
        let s_req = Arc::clone(shared);
        let intr_req = Arc::clone(interrupt);
        let require_fn = Function::new(
            ctx.clone(),
            move |ctx: Ctx<'js>, rel_path: String| -> rquickjs::Result<Value<'js>> {
                execute_require(&ctx, &s_req, &intr_req, &rel_path)
            },
        )?;
        univox.set("require", require_fn)?;
    }

    ctx.globals().set("univox", univox)?;
    Ok(())
}

fn execute_require<'js>(
    ctx: &Ctx<'js>,
    shared: &Arc<Mutex<SharedPluginState>>,
    interrupt: &Arc<InterruptState>,
    rel_path: &str,
) -> rquickjs::Result<Value<'js>> {
    let (plugin_id, plugin_dir, cache_key) = {
        let guard = shared.lock();
        let current = guard.loading_stack.last().map(|s| s.as_str());
        let resolved_rel = resolve_require_rel_path(current, rel_path)
            .map_err(|e| Exception::throw_message(ctx, &e))?;
        (guard.id.clone(), guard.dir.clone(), resolved_rel)
    };

    let reg = get_registry(ctx).map_err(|e| Exception::throw_message(ctx, &e))?;
    let modules: Object<'_> = reg.get("modules")?;

    if modules.contains_key(cache_key.as_str())? {
        return modules.get(cache_key.as_str());
    }

    let target_path = resolve_plugin_path(&plugin_dir, &cache_key)
        .map_err(|e| Exception::throw_message(ctx, &e))?;
    let canon_dir = std::fs::canonicalize(&plugin_dir)
        .map_err(|e| Exception::throw_message(ctx, &format!("plugin dir error: {e}")))?;
    let canon_file = std::fs::canonicalize(&target_path)
        .map_err(|e| Exception::throw_message(ctx, &format!("module not found '{cache_key}': {e}")))?;
    if !canon_file.starts_with(&canon_dir) {
        return Err(Exception::throw_message(
            ctx,
            &format!("path escapes plugin directory: {rel_path}"),
        ));
    }

    let meta = std::fs::metadata(&canon_file)
        .map_err(|e| Exception::throw_message(ctx, &format!("failed to stat '{cache_key}': {e}")))?;
    if meta.len() as usize > MAX_REQUIRE_FILE_BYTES {
        return Err(Exception::throw_message(
            ctx,
            &format!("module '{cache_key}' exceeds 1 MB size limit"),
        ));
    }

    let source = std::fs::read_to_string(&canon_file)
        .map_err(|e| Exception::throw_message(ctx, &format!("failed to read '{cache_key}': {e}")))?;

    {
        let mut guard = shared.lock();
        if guard.loading_stack.iter().any(|p| p == &cache_key) {
            return Err(Exception::throw_message(
                ctx,
                &format!("circular require detected: {cache_key}"),
            ));
        }
        guard.loading_stack.push(cache_key.clone());
    }
    let _stack_guard = LoadingStackGuard {
        shared: Arc::clone(shared),
    };

    let module_obj = Object::new(ctx.clone())?;
    let exports_obj = Object::new(ctx.clone())?;
    module_obj.set("exports", exports_obj.clone())?;
    module_obj.set("id", cache_key.as_str())?;

    let wrapped = format!(
        "(function(exports, module, require) {{\n\"use strict\";\n{source}\n}})"
    );
    let mut opts = EvalOptions::default();
    opts.global = true;
    opts.strict = true;
    opts.filename = Some(format!("@{plugin_id}/{cache_key}"));

    let wrapper_fn: Function<'_> = ctx
        .eval_with_options(wrapped, opts)
        .catch(ctx)
        .map_err(|e| {
            let msg = format_caught_error(ctx, e, interrupt);
            Exception::throw_message(ctx, &msg)
        })?;

    let univox_obj: Object<'_> = ctx.globals().get("univox")?;
    let require_fn: Function<'_> = univox_obj.get("require")?;

    wrapper_fn.call::<_, ()>((exports_obj, module_obj.clone(), require_fn))?;

    let final_exports: Value<'_> = module_obj.get("exports")?;
    modules.set(cache_key.as_str(), final_exports.clone())?;
    Ok(final_exports)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::plugin::{clear_logs, get_logs_json, invoke_hook, load_plugin, unload_plugin};

    static TEST_GUARD: std::sync::Mutex<()> = std::sync::Mutex::new(());

    fn make_temp_plugin(name: &str, files: &[(&str, &str)]) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "univox_js_test_{name}_{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        for (rel, content) in files {
            let p = dir.join(rel);
            if let Some(parent) = p.parent() {
                std::fs::create_dir_all(parent).unwrap();
            }
            std::fs::write(p, content).unwrap();
        }
        dir
    }

    #[test]
    fn sandbox_blocks_unsafe_globals() {
        let _g = TEST_GUARD.lock().unwrap_or_else(|e| e.into_inner());
        let dir = make_temp_plugin(
            "sandbox",
            &[(
                "main.js",
                r#"
                const forbidden = [
                    "process", "require", "fs", "os", "child_process",
                    "Bun", "Deno", "fetch", "XMLHttpRequest", "WebSocket"
                ];
                for (const name of forbidden) {
                    if (typeof globalThis[name] !== "undefined") {
                        throw new Error("forbidden global exposed: " + name);
                    }
                }
                // ES2023 features should work cleanly
                const arr = [3, 1, 2].toSorted();
                if (arr.join(",") !== "1,2,3") {
                    throw new Error("ES2023 Array.prototype.toSorted failed");
                }
                "#,
            )],
        );
        let res = load_plugin(
            "test.sandbox",
            "1.0.0",
            dir.to_str().unwrap(),
            "main.js",
            "[]",
            r#"["*"]"#,
            "{}",
        );
        assert!(res.is_ok(), "sandbox check failed: {res:?}");
        unload_plugin("test.sandbox");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn infinite_loop_trips_interrupt_and_auto_disables() {
        let _g = TEST_GUARD.lock().unwrap_or_else(|e| e.into_inner());
        let dir = make_temp_plugin(
            "loop",
            &[(
                "main.js",
                r#"
                univox.on("command", (_ctx) => {
                    while (true) {}
                });
                "#,
            )],
        );
        load_plugin(
            "test.loop",
            "1.0.0",
            dir.to_str().unwrap(),
            "main.js",
            r#"["commands"]"#,
            r#"["*"]"#,
            "{}",
        )
        .unwrap();

        STATE.lock().pending_events.clear();
        for _ in 0..MAX_CONSECUTIVE_FAULTS {
            let err = invoke_hook("test.loop", "command", r#"{"command":"spin"}"#).unwrap_err();
            assert!(
                err.contains("execution budget exceeded") || err.contains("interrupted"),
                "got: {err}"
            );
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
            &[(
                "main.js",
                r#"
                const chunks = [];
                for (let i = 0; i < 1000; i++) {
                    chunks.push("x".repeat(65536) + i);
                }
                "#,
            )],
        );
        let err = load_plugin(
            "test.mem",
            "1.0.0",
            dir.to_str().unwrap(),
            "main.js",
            "[]",
            r#"["*"]"#,
            "{}",
        )
        .unwrap_err();
        assert!(
            err.contains("out of memory") || err.contains("memory") || err.contains("interrupted"),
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
            &[(
                "main.js",
                r#"
                const pokeRes = univox.client.poke(1, "hi");
                if (pokeRes.ok !== false || pokeRes.error !== "permission_denied") {
                    throw new Error("poke must be denied");
                }

                if (univox.state.protocol() !== "voxcore") {
                    throw new Error("protocol mismatch");
                }
                if (univox.state.has_capability("rtmp_stream") !== true) {
                    throw new Error("rtmp_stream should be supported");
                }
                if (univox.state.has_capability("privilege_key") !== false) {
                    throw new Error("privilege_key should not be supported");
                }
                if (univox.plugin.id !== "test.full" || univox.plugin.version !== "1.0.0") {
                    throw new Error("plugin metadata mismatch");
                }

                const serialized = JSON.stringify({ a: 42, b: univox.config.get("greeting") });
                const parsed = JSON.parse(serialized);
                if (parsed.a !== 42 || parsed.b !== "yo") {
                    throw new Error("JSON/config check failed");
                }

                let capturedBuf = null;
                univox.on("command", (ctx) => {
                    if (ctx.command === "hello") {
                        univox.log("info", "cmd:" + (ctx.args ?? ""));
                        univox.chat.system_message("channel", "hi " + (ctx.args ?? ""));
                        return true;
                    }
                    if (ctx.command === "check_expired_buf" && capturedBuf) {
                        capturedBuf.get(0); // should throw outside mic_pcm
                    }
                    return false;
                });

                univox.on("mic_pcm", (buf) => {
                    capturedBuf = buf;
                    if (buf.len() !== 960) {
                        throw new Error("unexpected len: " + buf.len());
                    }
                    let threwOob = false;
                    try {
                        buf.get(960);
                    } catch (_e) {
                        threwOob = true;
                    }
                    if (!threwOob) {
                        throw new Error("out-of-bounds read must throw");
                    }
                    buf.scale(0.5);
                    buf.set(0, 0.25);
                    buf.clamp(-0.5, 0.5);
                });
                "#,
            )],
        );

        load_plugin(
            "test.full",
            "1.0.0",
            dir.to_str().unwrap(),
            "main.js",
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

        let expired_err = invoke_hook(
            "test.full",
            "command",
            r#"{"command":"check_expired_buf"}"#,
        )
        .unwrap_err();
        assert!(
            expired_err.contains("only valid during mic_pcm"),
            "unexpected error: {expired_err}"
        );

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
    fn promise_microtasks_drain_after_callback() {
        let _g = TEST_GUARD.lock().unwrap_or_else(|e| e.into_inner());
        let dir = make_temp_plugin(
            "microtask",
            &[(
                "main.js",
                r#"
                univox.on("command", async (ctx) => {
                    const value = await Promise.resolve(ctx.args + "_async");
                    univox.log("info", "resolved:" + value);
                    return true;
                });
                "#,
            )],
        );

        load_plugin(
            "test.microtask",
            "1.0.0",
            dir.to_str().unwrap(),
            "main.js",
            r#"["commands"]"#,
            r#"["*"]"#,
            "{}",
        )
        .unwrap();

        invoke_hook("test.microtask", "command", r#"{"command":"run","args":"ok"}"#).unwrap();
        let logs = get_logs_json("test.microtask");
        assert!(logs.contains("resolved:ok_async"), "logs were: {logs}");

        unload_plugin("test.microtask");
        clear_logs("test.microtask");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn require_loads_cached_modules_and_blocks_cycles_and_traversal() {
        let _g = TEST_GUARD.lock().unwrap_or_else(|e| e.into_inner());
        let dir = make_temp_plugin(
            "require",
            &[
                (
                    "main.js",
                    r#"
                    const a1 = univox.require("./lib/helper");
                    const a2 = univox.require("lib/helper.js");
                    if (a1.count !== 1 || a2.count !== 1 || a1 !== a2) {
                        throw new Error("module cache mismatch");
                    }
                    if (a1.greeting !== "hello from nested") {
                        throw new Error("nested relative require failed: " + a1.greeting);
                    }

                    // Path traversal must be rejected
                    let traversalBlocked = false;
                    try {
                        univox.require("../outside.js");
                    } catch (_e) {
                        traversalBlocked = true;
                    }
                    if (!traversalBlocked) {
                        throw new Error("traversal must fail");
                    }

                    // Non-.js extension must be rejected
                    let extBlocked = false;
                    try {
                        univox.require("lib/data.json");
                    } catch (_e) {
                        extBlocked = true;
                    }
                    if (!extBlocked) {
                        throw new Error("non-js require must fail");
                    }

                    // Circular require must be rejected
                    let cycleBlocked = false;
                    try {
                        univox.require("./cycle_a.js");
                    } catch (e) {
                        cycleBlocked = String(e).includes("circular");
                    }
                    if (!cycleBlocked) {
                        throw new Error("cycle must be rejected");
                    }
                    "#,
                ),
                (
                    "lib/helper.js",
                    r#"
                    const sub = require("./sub.js");
                    exports.count = 1;
                    exports.greeting = sub.text;
                    "#,
                ),
                (
                    "lib/sub.js",
                    r#"
                    module.exports = { text: "hello from nested" };
                    "#,
                ),
                ("lib/data.json", r#"{"x":1}"#),
                ("cycle_a.js", r#"require("./cycle_b.js");"#),
                ("cycle_b.js", r#"require("./cycle_a.js");"#),
            ],
        );

        let res = load_plugin(
            "test.require",
            "1.0.0",
            dir.to_str().unwrap(),
            "main.js",
            "[]",
            r#"["*"]"#,
            "{}",
        );
        assert!(res.is_ok(), "require test failed: {res:?}");

        unload_plugin("test.require");
        clear_logs("test.require");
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

    #[test]
    fn loads_real_bundled_entry_sound_js() {
        let _g = TEST_GUARD.lock().unwrap_or_else(|e| e.into_inner());
        let asset_dir = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("..")
            .join("assets")
            .join("plugins")
            .join("entry_sound");
        assert!(
            asset_dir.join("main.js").exists(),
            "missing bundled entry_sound/main.js at {}",
            asset_dir.display()
        );

        load_plugin(
            "univox.entry_sound",
            "1.0.0",
            asset_dir.to_str().unwrap(),
            "main.js",
            r#"["events.read","audio.inject","audio.sfx","storage"]"#,
            r#"["*"]"#,
            r#"{"sound_file":"","local_echo":true,"delay_ms":1000,"gain":1.0}"#,
        )
        .unwrap();

        invoke_hook("univox.entry_sound", "connected", r#"{"protocol":"ts3"}"#).unwrap();
        invoke_hook("univox.entry_sound", "disconnected", r#"{}"#).unwrap();
        assert!(unload_plugin("univox.entry_sound"));
        clear_logs("univox.entry_sound");
    }
}
