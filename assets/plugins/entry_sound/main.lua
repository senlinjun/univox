local pending_timer = nil

local function cancel_pending()
  if pending_timer ~= nil then
    nek0.timer.cancel(pending_timer)
    pending_timer = nil
  end
end

nek0.on("connected", function(_ev)
  cancel_pending()
  local path = nek0.config.get("sound_file")
  if type(path) ~= "string" or path == "" then
    return
  end

  local delay_ms = tonumber(nek0.config.get("delay_ms")) or 1000
  if delay_ms < 10 then
    delay_ms = 10
  end

  local timer_id, err = nek0.timer.after(delay_ms, function()
    pending_timer = nil
    if not nek0.state.connected() then
      return
    end
    local sound = nek0.config.get("sound_file")
    if type(sound) ~= "string" or sound == "" then
      return
    end
    local echo = nek0.config.get("local_echo")
    if echo == nil then
      echo = true
    end
    local gain = tonumber(nek0.config.get("gain")) or 1.0
    local ok, inj_err = nek0.audio.inject_wav(sound, {
      local_echo = echo,
      gain = gain,
      interrupt = false,
    })
    if not ok then
      nek0.log("warn", "entry sound skipped: " .. tostring(inj_err))
    end
  end)

  if timer_id ~= nil then
    pending_timer = timer_id
  elseif err ~= nil then
    nek0.log("warn", "timer failed: " .. tostring(err))
  end
end)

nek0.on("disconnected", function(_ev)
  cancel_pending()
end)

nek0.on("unload", function(_ev)
  cancel_pending()
end)
