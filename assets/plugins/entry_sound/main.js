let pendingTimer = null;

function cancelPending() {
  if (pendingTimer !== null) {
    univox.timer.cancel(pendingTimer);
    pendingTimer = null;
  }
}

univox.on("connected", (_ev) => {
  cancelPending();
  const path = univox.config.get("sound_file");
  if (typeof path !== "string" || path.length === 0) {
    return;
  }

  let delayMs = Number(univox.config.get("delay_ms"));
  if (!Number.isFinite(delayMs)) {
    delayMs = 1000;
  }
  if (delayMs < 10) {
    delayMs = 10;
  }

  try {
    pendingTimer = univox.timer.after(delayMs, () => {
      pendingTimer = null;
      if (!univox.state.connected()) {
        return;
      }
      const sound = univox.config.get("sound_file");
      if (typeof sound !== "string" || sound.length === 0) {
        return;
      }
      const cfgEcho = univox.config.get("local_echo");
      const echo = cfgEcho === null || cfgEcho === undefined ? true : Boolean(cfgEcho);
      let gain = Number(univox.config.get("gain"));
      if (!Number.isFinite(gain)) {
        gain = 1.0;
      }
      const res = univox.audio.inject_wav(sound, {
        local_echo: echo,
        gain,
        interrupt: false,
      });
      if (!res.ok) {
        univox.log("warn", `entry sound skipped: ${res.error}`);
      }
    });
  } catch (err) {
    univox.log("warn", `timer failed: ${String(err)}`);
  }
});

univox.on("disconnected", (_ev) => {
  cancelPending();
});

univox.on("unload", (_ev) => {
  cancelPending();
});
