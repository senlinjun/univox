local pending_timer = nil

local function cancel_pending()
  if pending_timer ~= nil then
    univox.timer.cancel(pending_timer)
    pending_timer = nil
  end
end

univox.on("connected", function(_ev)
  cancel_pending()
  local path = univox.config.get("sound_file")
  if type(path) ~= "string" or path == "" then
    return
  end

  local delay_ms = tonumber(univox.config.get("delay_ms")) or 1000
  if delay_ms < 10 then
    delay_ms = 10
  end

  local timer_id, err = univox.timer.after(delay_ms, function()
    pending_timer = nil
    if not univox.state.connected() then
      return
    end
    local sound = univox.config.get("sound_file")
    if type(sound) ~= "string" or sound == "" then
      return
    end
    local echo = univox.config.get("local_echo")
    if echo == nil then
      echo = true
    end
    local gain = tonumber(univox.config.get("gain")) or 1.0
    local ok, inj_err = univox.audio.inject_wav(sound, {
      local_echo = echo,
      gain = gain,
      interrupt = false,
    })
    if not ok then
      univox.log("warn", "entry sound skipped: " .. tostring(inj_err))
    end
  end)

  if timer_id ~= nil then
    pending_timer = timer_id
  elseif err ~= nil then
    univox.log("warn", "timer failed: " .. tostring(err))
  end
end)

univox.on("disconnected", function(_ev)
  cancel_pending()
end)

univox.on("unload", function(_ev)
  cancel_pending()
end)
