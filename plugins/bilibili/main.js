// Bilibili Streamer third-party plugin entry point for Univox (VoxCore RTMP).

const api = univox.require("./api.js");
const ui = univox.require("./ui.js");

const state = {
  panelOpen: false,
  targetChannelId: 0,
  user: api.getStoredUser(),
  activeTab: "search",
  loading: false,
  banner: null,
  searchQuery: "",
  searchPage: 1,
  searchHasMore: false,
  searchResults: [],
  favFolders: [],
  selectedFavId: "",
  favPage: 1,
  favHasMore: false,
  favItems: [],
  toViewItems: [],
  historyItems: [],
  historyCursor: null,
  detail: null,
  detailLoading: false,
  detailError: null,
  detailMode: "parts",
  preferredQn: Number(univox.config.get("preferred_quality")) || 80,
  autoNext: univox.config.get("auto_next_part") !== false,
  streamPassword: "",
  loginModal: null,
  qrPollTimer: null,
  queueModalOpen: false,
  playback: null,
  switching: false,
};

function stopQrTimer() {
  if (state.qrPollTimer !== null) {
    univox.timer.cancel(state.qrPollTimer);
    state.qrPollTimer = null;
  }
}

function render(openIfClosed = false) {
  const spec = ui.buildPanelSpec(state);
  if (openIfClosed && !state.panelOpen) {
    state.panelOpen = true;
    univox.ui.open_panel(spec);
  } else if (state.panelOpen) {
    univox.ui.update_panel(spec);
  }
}

function setBanner(level, text) {
  state.banner = text ? { level, text } : null;
  render();
}

async function refreshAccount(silent = false) {
  if (!silent) {
    state.loading = true;
    render();
  }
  try {
    state.user = await api.fetchNav();
  } catch (err) {
    if (!silent) {
      setBanner("warn", `刷新账号状态失败: ${String(err.message || err)}`);
    }
  } finally {
    state.loading = false;
    render();
  }
}

async function startQrCode() {
  stopQrTimer();
  if (!state.loginModal) return;
  state.loginModal.loading = true;
  state.loginModal.error = null;
  state.loginModal.qrUrl = "";
  state.loginModal.qrcodeKey = "";
  state.loginModal.statusText = "正在申请二维码...";
  render();
  try {
    const qr = await api.generateQrCode();
    if (!state.loginModal || state.loginModal.mode !== "qr") return;
    state.loginModal.loading = false;
    state.loginModal.qrUrl = qr.url;
    state.loginModal.qrcodeKey = qr.qrcode_key;
    state.loginModal.statusText = "等待扫码...";
    render();
    scheduleQrPoll();
  } catch (err) {
    if (!state.loginModal) return;
    state.loginModal.loading = false;
    state.loginModal.error = String(err.message || err);
    render();
  }
}

function scheduleQrPoll() {
  stopQrTimer();
  if (!state.loginModal || state.loginModal.mode !== "qr" || !state.loginModal.qrcodeKey) {
    return;
  }
  state.qrPollTimer = univox.timer.after(2000, async () => {
    state.qrPollTimer = null;
    if (!state.loginModal || state.loginModal.mode !== "qr" || !state.loginModal.qrcodeKey) {
      return;
    }
    try {
      const res = await api.pollQrCode(state.loginModal.qrcodeKey);
      if (!state.loginModal) return;
      state.loginModal.statusText = res.message;
      if (res.status === "success") {
        state.user = res.user;
        state.loginModal = null;
        stopQrTimer();
        setBanner("success", `已登录：${(res.user && res.user.uname) || "Bilibili"}`);
        await loadActiveTabData(true);
        return;
      }
      render();
      if (res.status === "waiting" || res.status === "scanned") {
        scheduleQrPoll();
      }
    } catch (err) {
      if (!state.loginModal) return;
      state.loginModal.error = String(err.message || err);
      render();
    }
  });
}

async function openLoginModal() {
  state.loginModal = {
    mode: "qr",
    loading: false,
    error: null,
    qrUrl: "",
    qrcodeKey: "",
    statusText: "",
    cookieDraft: "",
  };
  render();
  await startQrCode();
}

async function loadActiveTabData(force = false) {
  if (state.activeTab === "fav") {
    if (!state.user || !state.user.isLogin) {
      render();
      return;
    }
    if (!force && state.favFolders.length > 0) {
      render();
      return;
    }
    state.loading = true;
    state.banner = null;
    render();
    try {
      state.favFolders = await api.getFavFolders(state.user.mid);
      if (state.favFolders.length > 0) {
        if (!state.favFolders.some((f) => f.id === state.selectedFavId)) {
          state.selectedFavId = state.favFolders[0].id;
        }
        state.favPage = 1;
        const res = await api.getFavResources(state.selectedFavId, 1);
        state.favItems = res.items;
        state.favHasMore = res.has_more;
      } else {
        state.favItems = [];
        state.favHasMore = false;
      }
    } catch (err) {
      state.banner = { level: "error", text: String(err.message || err) };
    } finally {
      state.loading = false;
      render();
    }
    return;
  }

  if (state.activeTab === "toview") {
    if (!state.user || !state.user.isLogin) {
      render();
      return;
    }
    if (!force && state.toViewItems.length > 0) {
      render();
      return;
    }
    state.loading = true;
    state.banner = null;
    render();
    try {
      state.toViewItems = await api.getWatchLater();
    } catch (err) {
      state.banner = { level: "error", text: String(err.message || err) };
    } finally {
      state.loading = false;
      render();
    }
    return;
  }

  if (state.activeTab === "history") {
    if (!state.user || !state.user.isLogin) {
      render();
      return;
    }
    if (!force && state.historyItems.length > 0) {
      render();
      return;
    }
    state.loading = true;
    state.banner = null;
    render();
    try {
      const res = await api.getHistory(null);
      state.historyItems = res.items;
      state.historyCursor = res.next_cursor;
    } catch (err) {
      state.banner = { level: "error", text: String(err.message || err) };
    } finally {
      state.loading = false;
      render();
    }
  }
}

async function openVideoDetail(ref, autoPlayPage = null) {
  state.loading = true;
  state.banner = null;
  render();
  try {
    const detail = await api.getVideoDetail(ref);
    state.detail = detail;
    state.detailMode = "parts";
    state.detailError = null;
    state.detailLoading = false;
    state.autoNext = univox.config.get("auto_next_part") !== false;
    state.loading = false;
    render();

    if (autoPlayPage !== null) {
      const idx = Math.max(0, Math.min(detail.pages.length - 1, autoPlayPage - 1));
      await startQueueAt(buildPartsQueue(detail), idx, false);
    }
  } catch (err) {
    state.loading = false;
    setBanner("error", String(err.message || err));
  }
}

async function handleSearchOrLink(rawInput, autoPlayDirect = false) {
  const query = String(rawInput || "").trim();
  state.searchQuery = query;
  const parsed = api.parseInput(query);
  if (parsed.kind === "empty") {
    render();
    return;
  }
  if (parsed.kind === "short_url") {
    state.loading = true;
    state.banner = null;
    render();
    try {
      const resolved = await api.resolveShortUrl(parsed.url);
      state.loading = false;
      await openVideoDetail(resolved, autoPlayDirect ? resolved.page || 1 : null);
    } catch (err) {
      state.loading = false;
      setBanner("error", String(err.message || err));
    }
    return;
  }
  if (parsed.kind === "video") {
    await openVideoDetail(parsed, autoPlayDirect ? parsed.page || 1 : null);
    return;
  }

  state.activeTab = "search";
  state.loading = true;
  state.banner = null;
  state.searchPage = 1;
  render();
  try {
    const res = await api.searchVideos(parsed.keyword, 1);
    state.searchResults = res.items;
    state.searchHasMore = res.has_more;
  } catch (err) {
    state.banner = { level: "error", text: String(err.message || err) };
  } finally {
    state.loading = false;
    render();
  }
}

function buildPartsQueue(detail) {
  return detail.pages.map((p, idx) => ({
    itemId: `${detail.bvid}:${p.cid}`,
    bvid: detail.bvid,
    aid: detail.aid,
    cid: p.cid,
    title: p.part_title || detail.title,
    videoTitle: detail.title,
    partLabel: `P${p.page || idx + 1}`,
    durationSecs: p.duration_secs || detail.duration_secs || 0,
  }));
}

function buildCollectionQueue(detail) {
  return detail.season_episodes.map((ep, idx) => ({
    itemId: `${ep.bvid}:${ep.cid}`,
    bvid: ep.bvid,
    aid: ep.aid,
    cid: ep.cid,
    title: ep.title,
    videoTitle: detail.season_title || detail.title,
    partLabel: `第${idx + 1}集`,
    durationSecs: ep.duration_secs || 0,
  }));
}

async function startQueueAt(queue, index, closeDetail = true) {
  if (!univox.state.connected()) {
    state.detailError = "请先连接到 VoxCore 服务器并加入频道";
    if (!state.detail) setBanner("error", state.detailError);
    else render();
    return;
  }
  if (!univox.state.has_capability("rtmp_stream")) {
    state.detailError = "当前服务器不支持 RTMP 频道推流（需要 VoxCore 服务器）";
    if (!state.detail) setBanner("error", state.detailError);
    else render();
    return;
  }
  const channelId =
    state.targetChannelId > 0 ? state.targetChannelId : univox.state.own_channel_id();
  if (!channelId) {
    state.detailError = "请先加入一个频道";
    render();
    return;
  }
  if (!Array.isArray(queue) || index < 0 || index >= queue.length) {
    return;
  }

  const item = queue[index];
  const sameChannelActive =
    state.playback &&
    state.playback.channelId === channelId &&
    univox.rtmp.status().active;

  state.detailLoading = true;
  state.detailError = null;
  state.loading = true;
  render();

  try {
    const playInfo = await api.getPlayUrl(item.bvid, item.cid, state.preferredQn);
    const streamTitle = `${item.partLabel} ${item.title}`;
    const spec = {
      channel_id: channelId,
      title: streamTitle,
      password: state.streamPassword || "",
      item_id: item.itemId,
      video_urls: playInfo.video_urls,
      audio_urls: playInfo.audio_urls,
      headers: playInfo.headers,
      duration_ms:
        playInfo.duration_ms > 0 ? playInfo.duration_ms : item.durationSecs * 1000,
    };

    const res = sameChannelActive
      ? univox.rtmp.switch_url(spec)
      : univox.rtmp.publish_url(spec);

    if (!res.ok) {
      throw new Error(res.error || "推流启动失败");
    }

    state.playback = {
      channelId,
      queue,
      currentIndex: index,
      activeItemId: item.itemId,
      qualityLabel: playInfo.quality_label,
    };
    if (closeDetail) {
      state.detail = null;
    }
    state.detailLoading = false;
    state.loading = false;
    state.banner = { level: "success", text: `开始推流：${streamTitle}` };
    render();

    if (univox.config.get("announce_in_chat") === true) {
      univox.chat.system_message("channel", `Bilibili 正在播放：${streamTitle}`);
    }
  } catch (err) {
    state.detailLoading = false;
    state.loading = false;
    const msg = String(err.message || err);
    if (state.detail) {
      state.detailError = msg;
    } else {
      state.banner = { level: "error", text: msg };
    }
    render();
  }
}

async function switchRelative(delta) {
  const pb = state.playback;
  if (!pb || state.switching) return;
  const nextIdx = pb.currentIndex + delta;
  if (nextIdx < 0 || nextIdx >= pb.queue.length) {
    univox.toast(delta > 0 ? "已经是最后一 P" : "已经是第一 P");
    return;
  }
  state.switching = true;
  try {
    await startQueueAt(pb.queue, nextIdx, false);
  } finally {
    state.switching = false;
  }
}

function stopStreaming() {
  const pb = state.playback;
  const cid = pb ? pb.channelId : univox.state.own_channel_id();
  if (cid) {
    univox.rtmp.stop(cid, "stopped");
  }
  state.playback = null;
  state.queueModalOpen = false;
  render();
}

// ─── Event & Hook Handlers ──────────────────────────────────────────────────

univox.on("ui_action", async (ctx) => {
  const cid = Number(ctx.channel_id) || 0;
  if (cid > 0) {
    state.targetChannelId = cid;
  } else if (univox.state.connected()) {
    state.targetChannelId = univox.state.own_channel_id();
  }
  render(true);
  if (state.user) {
    await refreshAccount(true);
  } else {
    try {
      await api.ensureBuvid();
    } catch (_) {}
  }
});

univox.on("ui_event", async (ev) => {
  const type = ev.event_type;
  const id = ev.id || "";

  if (type === "panel_closed") {
    state.panelOpen = false;
    stopQrTimer();
    return;
  }

  if (type === "tab_change") {
    state.activeTab = id;
    await loadActiveTabData(false);
    return;
  }

  if (type === "submit") {
    if (id === "search_input") {
      await handleSearchOrLink(ev.value, false);
    } else if (id === "cookie_input" && state.loginModal) {
      state.loginModal.loading = true;
      state.loginModal.error = null;
      render();
      try {
        const user = await api.importCookieString(ev.value);
        state.user = user;
        state.loginModal = null;
        stopQrTimer();
        setBanner("success", `已通过 Cookie 登录：${user.uname}`);
        await loadActiveTabData(true);
      } catch (err) {
        if (state.loginModal) {
          state.loginModal.loading = false;
          state.loginModal.error = String(err.message || err);
          render();
        }
      }
    }
    return;
  }

  if (type === "change") {
    if (id === "fav_folder") {
      state.selectedFavId = String(ev.value || "");
      state.favPage = 1;
      state.loading = true;
      render();
      try {
        const res = await api.getFavResources(state.selectedFavId, 1);
        state.favItems = res.items;
        state.favHasMore = res.has_more;
      } catch (err) {
        state.banner = { level: "error", text: String(err.message || err) };
      } finally {
        state.loading = false;
        render();
      }
    } else if (id === "login_mode" && state.loginModal) {
      state.loginModal.mode = ev.value === "cookie" ? "cookie" : "qr";
      state.loginModal.error = null;
      if (state.loginModal.mode === "qr") {
        await startQrCode();
      } else {
        stopQrTimer();
        render();
      }
    } else if (id === "cookie_input" && state.loginModal) {
      state.loginModal.cookieDraft = String(ev.value || "");
    } else if (id === "detail_quality") {
      state.preferredQn = Number(ev.value) || 80;
      render();
    } else if (id === "detail_auto_next" || id === "now_playing_auto_next") {
      state.autoNext = Boolean(ev.value);
      render();
    } else if (id === "detail_password") {
      state.streamPassword = String(ev.value || "");
    } else if (id === "detail_mode") {
      state.detailMode = ev.value === "collection" ? "collection" : "parts";
      if (state.detailMode === "collection") {
        state.autoNext = univox.config.get("auto_next_collection") !== false;
      } else {
        state.autoNext = univox.config.get("auto_next_part") !== false;
      }
      render();
    }
    return;
  }

  if (type === "click") {
    if (id === "open_login") {
      await openLoginModal();
    } else if (id === "close_login") {
      stopQrTimer();
      state.loginModal = null;
      render();
    } else if (id === "qr_refresh") {
      await startQrCode();
    } else if (id === "qr_open_url" && state.loginModal && state.loginModal.qrUrl) {
      univox.ui.open_url(state.loginModal.qrUrl);
    } else if (id === "qr_copy_url" && state.loginModal && state.loginModal.qrUrl) {
      univox.ui.copy_text(state.loginModal.qrUrl);
    } else if (id === "refresh_account") {
      await refreshAccount(false);
    } else if (id === "logout") {
      await api.logout();
      state.user = null;
      state.favFolders = [];
      state.favItems = [];
      state.toViewItems = [];
      state.historyItems = [];
      setBanner("info", "已退出哔哩哔哩账号");
    } else if (id === "close_detail") {
      state.detail = null;
      state.detailError = null;
      render();
    } else if (id === "open_queue") {
      state.queueModalOpen = true;
      render();
    } else if (id === "close_queue") {
      state.queueModalOpen = false;
      render();
    } else if (id === "toggle_auto_next") {
      state.autoNext = !state.autoNext;
      render();
    } else if (id === "prev_part") {
      await switchRelative(-1);
    } else if (id === "next_part") {
      await switchRelative(1);
    } else if (id === "stop_stream") {
      stopStreaming();
    } else if (id === "load_more_search") {
      state.loading = true;
      render();
      try {
        const nextPage = state.searchPage + 1;
        const res = await api.searchVideos(state.searchQuery, nextPage);
        state.searchPage = nextPage;
        state.searchResults = state.searchResults.concat(res.items);
        state.searchHasMore = res.has_more;
      } catch (err) {
        state.banner = { level: "error", text: String(err.message || err) };
      } finally {
        state.loading = false;
        render();
      }
    } else if (id === "load_more_fav" && state.selectedFavId) {
      state.loading = true;
      render();
      try {
        const nextPage = state.favPage + 1;
        const res = await api.getFavResources(state.selectedFavId, nextPage);
        state.favPage = nextPage;
        state.favItems = state.favItems.concat(res.items);
        state.favHasMore = res.has_more;
      } catch (err) {
        state.banner = { level: "error", text: String(err.message || err) };
      } finally {
        state.loading = false;
        render();
      }
    } else if (id === "load_more_history" && state.historyCursor) {
      state.loading = true;
      render();
      try {
        const res = await api.getHistory(state.historyCursor);
        state.historyItems = state.historyItems.concat(res.items);
        state.historyCursor = res.next_cursor;
      } catch (err) {
        state.banner = { level: "error", text: String(err.message || err) };
      } finally {
        state.loading = false;
        render();
      }
    }
    return;
  }

  if (type === "item_tap" || type === "item_action") {
    if (id.startsWith("video:")) {
      const bvid = id.slice(6);
      await openVideoDetail({ bvid });
    } else if (id.startsWith("play_part:") && state.detail) {
      const idx = Number(id.slice(10));
      await startQueueAt(buildPartsQueue(state.detail), idx, true);
    } else if (id.startsWith("play_ep:") && state.detail) {
      const idx = Number(id.slice(8));
      await startQueueAt(buildCollectionQueue(state.detail), idx, true);
    } else if (id.startsWith("queue_jump:") && state.playback) {
      const idx = Number(id.slice(11));
      state.queueModalOpen = false;
      await startQueueAt(state.playback.queue, idx, false);
    }
  }
});

univox.on("command", async (ctx) => {
  if (ctx.command !== "bili") return false;
  const arg = String(ctx.args || "").trim();
  const lower = arg.toLowerCase();
  if (lower === "next") {
    await switchRelative(1);
    return true;
  }
  if (lower === "prev") {
    await switchRelative(-1);
    return true;
  }
  if (lower === "stop") {
    stopStreaming();
    return true;
  }
  state.targetChannelId = univox.state.own_channel_id();
  render(true);
  if (arg) {
    const parsed = api.parseInput(arg);
    await handleSearchOrLink(arg, parsed.kind === "video" || parsed.kind === "short_url");
  }
  return true;
});

univox.on("rtmp_push_item_finished", async (ev) => {
  const pb = state.playback;
  if (!pb || ev.item_id !== pb.activeItemId) return;

  if (!ev.ok) {
    setBanner("error", `推流中断：${ev.error || "未知错误"}`);
    if (state.autoNext && pb.currentIndex + 1 < pb.queue.length) {
      await switchRelative(1);
    } else {
      univox.rtmp.stop(pb.channelId, "error");
      state.playback = null;
      render();
    }
    return;
  }

  if (state.autoNext && pb.currentIndex + 1 < pb.queue.length) {
    await switchRelative(1);
  } else {
    univox.rtmp.stop(pb.channelId, "finished");
    state.playback = null;
    setBanner("info", "播放队列已全部播完");
  }
});

univox.on("rtmp_stream_stopped", (ev) => {
  const pb = state.playback;
  if (pb && Number(ev.channel_id) === pb.channelId) {
    state.playback = null;
    state.queueModalOpen = false;
    render();
  }
});

univox.on("rtmp_push_state", (ev) => {
  const st = ev && ev.status;
  if (st && st.state === "error" && st.error && state.playback) {
    setBanner("error", st.error);
  }
});

univox.on("config_changed", (cfg) => {
  if (cfg && cfg.preferred_quality) {
    state.preferredQn = Number(cfg.preferred_quality) || 80;
  }
  if (cfg && cfg.auto_next_part !== undefined) {
    state.autoNext = Boolean(cfg.auto_next_part);
  }
  render();
});

univox.on("disconnected", () => {
  stopQrTimer();
  state.playback = null;
  state.queueModalOpen = false;
  render();
});

univox.on("unload", () => {
  stopQrTimer();
});
