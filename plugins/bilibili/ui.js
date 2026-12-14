// Declarative JSON UI spec builder for Univox's generic PluginPanelScreen.

const IMG_HEADERS = {
  Referer: "https://www.bilibili.com/",
  "User-Agent":
    "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36",
};

function formatDuration(secs) {
  const total = Math.max(0, Math.floor(Number(secs) || 0));
  const h = Math.floor(total / 3600);
  const m = Math.floor((total % 3600) / 60);
  const s = total % 60;
  const mm = String(m).padStart(2, "0");
  const ss = String(s).padStart(2, "0");
  return h > 0 ? `${h}:${mm}:${ss}` : `${mm}:${ss}`;
}

function buildHeader(state) {
  const user = state.user;
  if (user && user.isLogin) {
    return {
      avatar_url: user.face || "",
      avatar_headers: IMG_HEADERS,
      title: user.uname || `UID ${user.mid}`,
      subtitle: `UID: ${user.mid}`,
      badge: user.vipLabel || "",
      actions: [
        { id: "refresh_account", icon: "refresh", tooltip: "Refresh account" },
        { id: "logout", label: "退出", icon: "logout", style: "danger" },
      ],
    };
  }
  return {
    title: "未登录哔哩哔哩",
    subtitle: "登录后可浏览收藏夹、稍后再看、历史记录并解锁 1080P",
    actions: [
      { id: "open_login", label: "登录", icon: "login", style: "filled" },
    ],
  };
}

function buildLoginModal(state) {
  const login = state.loginModal;
  if (!login) return null;

  const controls = [
    {
      type: "chips",
      id: "login_mode",
      value: login.mode,
      options: [
        { value: "qr", label: "扫码登录" },
        { value: "cookie", label: "Cookie 登录" },
      ],
    },
  ];

  if (login.mode === "qr") {
    const actions = [
      { id: "qr_refresh", label: "刷新二维码", icon: "refresh" },
    ];
    if (login.qrUrl) {
      actions.push({
        id: "qr_open_url",
        label: "在哔哩哔哩打开",
        icon: "open_in_new",
      });
      actions.push({
        id: "qr_copy_url",
        label: "复制登录链接",
        icon: "copy",
      });
    }
    controls.push({
      type: "qr_code",
      data: login.qrUrl || "",
      status: login.statusText || "正在获取二维码...",
      caption: "手机哔哩哔哩 App 扫码，或复制链接 / 在 App 中打开",
      actions,
    });
  } else {
    controls.push({
      type: "text",
      text: "粘贴包含 SESSDATA=...; bili_jct=... 的完整浏览器 Cookie：",
      muted: true,
    });
    controls.push({
      type: "text_input",
      id: "cookie_input",
      label: "Cookie",
      placeholder: "SESSDATA=...; bili_jct=...; DedeUserID=...",
      value: login.cookieDraft || "",
      multiline: true,
      submit_label: "验证并登录",
    });
  }

  return {
    title: "登录哔哩哔哩",
    close_id: "close_login",
    loading: Boolean(login.loading),
    banner: login.error ? { level: "error", text: login.error } : null,
    controls,
    items: [],
  };
}

function buildDetailModal(state) {
  const detail = state.detail;
  if (!detail) return null;

  const hasCollection =
    Array.isArray(detail.season_episodes) && detail.season_episodes.length > 0;
  const mode =
    state.detailMode === "collection" && hasCollection ? "collection" : "parts";

  const controls = [
    {
      type: "text",
      text: `${detail.author || "UP主"} · ${detail.bvid} · ${formatDuration(detail.duration_secs)}`,
      muted: true,
    },
    {
      type: "chips",
      id: "detail_quality",
      label: "推流清晰度",
      value: String(state.preferredQn || 80),
      options: [
        { value: "80", label: "1080P" },
        { value: "64", label: "720P" },
        { value: "32", label: "480P" },
        { value: "16", label: "360P" },
      ],
    },
    {
      type: "switch",
      id: "detail_auto_next",
      label: mode === "collection" ? "自动连播合集下一集" : "自动播放下一 P",
      value: Boolean(state.autoNext),
    },
    {
      type: "text_input",
      id: "detail_password",
      label: "频道直播密码（可选）",
      placeholder: "留空则公开观看",
      value: state.streamPassword || "",
      obscure: true,
    },
  ];

  if (hasCollection) {
    controls.push({
      type: "chips",
      id: "detail_mode",
      value: mode,
      options: [
        { value: "parts", label: `分P (${detail.pages.length})` },
        {
          value: "collection",
          label: `合集: ${detail.season_title || "系列"} (${detail.season_episodes.length})`,
        },
      ],
    });
  }

  const activeItemId = state.playback ? state.playback.activeItemId : "";
  const items =
    mode === "collection"
      ? detail.season_episodes.map((ep, idx) => {
          const itemId = `${ep.bvid}:${ep.cid}`;
          return {
            id: `play_ep:${idx}`,
            title: `${idx + 1}. ${ep.title}`,
            meta: formatDuration(ep.duration_secs),
            badge: ep.bvid,
            active: activeItemId === itemId,
            trailing_action: {
              id: "play",
              icon: "play_arrow",
              label: "推流此集",
            },
          };
        })
      : detail.pages.map((p, idx) => {
          const itemId = `${detail.bvid}:${p.cid}`;
          return {
            id: `play_part:${idx}`,
            title: `P${p.page} · ${p.part_title}`,
            meta: formatDuration(p.duration_secs),
            active: activeItemId === itemId,
            trailing_action: {
              id: "play",
              icon: "play_arrow",
              label: "推流此P",
            },
          };
        });

  return {
    title: detail.title || detail.bvid,
    close_id: "close_detail",
    loading: Boolean(state.detailLoading),
    banner: state.detailError ? { level: "error", text: state.detailError } : null,
    controls,
    items,
  };
}

function buildQueueModal(state) {
  if (!state.queueModalOpen || !state.playback) return null;
  const pb = state.playback;
  return {
    title: `当前播放队列 (${pb.currentIndex + 1}/${pb.queue.length})`,
    close_id: "close_queue",
    controls: [
      {
        type: "switch",
        id: "now_playing_auto_next",
        label: "自动播放下一 P / 下一集",
        value: Boolean(state.autoNext),
      },
    ],
    items: pb.queue.map((q, idx) => ({
      id: `queue_jump:${idx}`,
      title: `${q.partLabel} · ${q.title}`,
      meta: formatDuration(q.durationSecs),
      active: idx === pb.currentIndex,
      trailing_action: {
        id: "jump",
        icon: "play_arrow",
        label: "切换至此P",
      },
    })),
  };
}

function buildNowPlaying(state) {
  const pb = state.playback;
  if (!pb || !pb.queue || pb.queue.length === 0) return null;
  const cur = pb.queue[pb.currentIndex];
  if (!cur) return null;
  return {
    title: cur.title,
    subtitle: `${cur.partLabel}${pb.qualityLabel ? ` · ${pb.qualityLabel}` : ""}`,
    badge: `P${pb.currentIndex + 1}/${pb.queue.length}`,
    sync_rtmp_progress: true,
    duration_ms: (cur.durationSecs || 0) * 1000,
    actions: [
      {
        id: "toggle_auto_next",
        icon: "auto_mode",
        tooltip: "自动连播下一P",
        active: Boolean(state.autoNext),
      },
      { id: "prev_part", icon: "skip_previous", tooltip: "上一P" },
      { id: "next_part", icon: "skip_next", tooltip: "下一P" },
      { id: "open_queue", icon: "queue_music", tooltip: "播放队列" },
      { id: "stop_stream", icon: "stop", tooltip: "停止推流", style: "danger" },
    ],
  };
}

function videoSummaryToCard(v) {
  return {
    id: `video:${v.bvid}`,
    title: v.title || v.bvid,
    subtitle: v.author || "",
    meta: formatDuration(v.duration_secs),
    thumbnail_url: v.cover || "",
    thumbnail_headers: IMG_HEADERS,
    badge: v.bvid,
  };
}

function buildPanelSpec(state) {
  const tab = state.activeTab || "search";
  const controls = [
    {
      type: "search_bar",
      id: "search_input",
      placeholder: "输入关键词、BV号、av号或 bilibili / b23.tv 链接...",
      value: state.searchQuery || "",
      submit_label: "搜索/解析",
    },
  ];

  let list = [];
  let emptyText = "";
  let loadMore = null;

  if (tab === "search") {
    list = state.searchResults || [];
    emptyText = state.searchQuery
      ? "未找到相关视频"
      : "输入关键词搜索，或直接粘贴 BV 号 / 视频链接立即选 P 推流";
    if (state.searchHasMore) {
      loadMore = {
        id: "load_more_search",
        label: "加载更多搜索结果",
        loading: Boolean(state.loading),
      };
    }
  } else if (tab === "fav") {
    if (!state.user || !state.user.isLogin) {
      emptyText = "请先登录哔哩哔哩账号以查看收藏夹";
    } else {
      if (Array.isArray(state.favFolders) && state.favFolders.length > 0) {
        controls.push({
          type: "select",
          id: "fav_folder",
          label: "收藏夹",
          value: state.selectedFavId || state.favFolders[0].id,
          options: state.favFolders.map((f) => ({
            value: f.id,
            label: `${f.title} (${f.media_count})`,
          })),
        });
      }
      list = state.favItems || [];
      emptyText = "当前收藏夹暂无视频";
      if (state.favHasMore) {
        loadMore = {
          id: "load_more_fav",
          label: "加载更多收藏",
          loading: Boolean(state.loading),
        };
      }
    }
  } else if (tab === "toview") {
    if (!state.user || !state.user.isLogin) {
      emptyText = "请先登录哔哩哔哩账号以查看稍后再看";
    } else {
      list = state.toViewItems || [];
      emptyText = "稍后再看列表为空";
    }
  } else if (tab === "history") {
    if (!state.user || !state.user.isLogin) {
      emptyText = "请先登录哔哩哔哩账号以查看观看历史";
    } else {
      list = state.historyItems || [];
      emptyText = "暂无观看历史";
      if (state.historyCursor) {
        loadMore = {
          id: "load_more_history",
          label: "加载更多历史",
          loading: Boolean(state.loading),
        };
      }
    }
  }

  let banner = state.banner || null;
  if (!banner && !univox.state.connected()) {
    banner = {
      level: "info",
      text: "当前未连接服务器：可先登录或浏览，连接 VoxCore 频道后即可推流",
    };
  }

  const modal =
    buildLoginModal(state) ||
    buildDetailModal(state) ||
    buildQueueModal(state);

  return {
    title: "Bilibili Streamer",
    loading: Boolean(state.loading),
    header: buildHeader(state),
    banner,
    tabs: {
      active: tab,
      items: [
        { id: "search", label: "搜索 / 链接" },
        { id: "fav", label: "收藏夹" },
        { id: "toview", label: "稍后再看" },
        { id: "history", label: "历史记录" },
      ],
    },
    controls,
    items: list.map(videoSummaryToCard),
    empty_text: emptyText,
    load_more: loadMore,
    modal,
    now_playing: buildNowPlaying(state),
  };
}

module.exports = {
  IMG_HEADERS,
  formatDuration,
  buildPanelSpec,
};
