// Bilibili Web API client following pskdje/bilibili-API-collect.

const wbi = require("./wbi.js");

const USER_AGENT =
  "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36";

const DEFAULT_REFERER = "https://www.bilibili.com/";

const QUALITY_LABELS = {
  120: "4K",
  116: "1080P60",
  112: "1080P+",
  80: "1080P",
  74: "720P60",
  64: "720P",
  32: "480P",
  16: "360P",
};

const AUDIO_PRIORITY = [30280, 30232, 30216];

function loadJsonStorage(key, fallback) {
  const v = univox.storage.get(key);
  return v !== null && v !== undefined ? v : fallback;
}

function getCookiesMap() {
  const saved = loadJsonStorage("cookies", {});
  return saved && typeof saved === "object" && !Array.isArray(saved) ? saved : {};
}

function saveCookiesMap(cookies) {
  univox.storage.set("cookies", cookies);
}

function getStoredUser() {
  return loadJsonStorage("user", null);
}

function saveStoredUser(user) {
  if (user) {
    univox.storage.set("user", user);
  } else {
    univox.storage.remove("user");
  }
}

function getStoredWbi() {
  return loadJsonStorage("wbi", null);
}

function saveStoredWbi(info) {
  univox.storage.set("wbi", info);
}

function formatCookieHeader(cookies) {
  return Object.entries(cookies)
    .filter(([k, v]) => k && v !== undefined && v !== null && String(v) !== "")
    .map(([k, v]) => `${k}=${v}`)
    .join("; ");
}

function buildHeaders(referer, origin) {
  const headers = {
    "User-Agent": USER_AGENT,
    Referer: referer || DEFAULT_REFERER,
    Origin: origin || "https://www.bilibili.com",
    Accept: "application/json, text/plain, */*",
  };
  const cookieStr = formatCookieHeader(getCookiesMap());
  if (cookieStr) {
    headers.Cookie = cookieStr;
  }
  return headers;
}

function applySetCookies(setCookies) {
  if (!Array.isArray(setCookies) || setCookies.length === 0) return false;
  const cookies = getCookiesMap();
  let changed = false;
  for (const line of setCookies) {
    if (typeof line !== "string") continue;
    const first = line.split(";")[0];
    const eq = first.indexOf("=");
    if (eq <= 0) continue;
    const name = first.slice(0, eq).trim();
    const value = first.slice(eq + 1).trim();
    if (name && value) {
      cookies[name] = value;
      changed = true;
    }
  }
  if (changed) {
    saveCookiesMap(cookies);
  }
  return changed;
}

function encodeQuery(params) {
  if (!params || typeof params !== "object") return "";
  const parts = [];
  for (const [k, v] of Object.entries(params)) {
    if (v === undefined || v === null) continue;
    parts.push(`${wbi.encodeRfc3986(k)}=${wbi.encodeRfc3986(v)}`);
  }
  return parts.join("&");
}

function stripSearchHtml(raw) {
  if (typeof raw !== "string") return "";
  return raw
    .replace(/<[^>]*>/g, "")
    .replace(/&amp;/g, "&")
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&quot;/g, '"')
    .replace(/&#39;/g, "'")
    .trim();
}

function normalizeCoverUrl(url) {
  if (typeof url !== "string" || url.length === 0) return "";
  if (url.startsWith("//")) return `https:${url}`;
  if (url.startsWith("http://")) return `https://${url.slice(7)}`;
  return url;
}

function parseDurationToSeconds(raw) {
  if (typeof raw === "number" && Number.isFinite(raw)) {
    return Math.max(0, Math.floor(raw));
  }
  if (typeof raw === "string") {
    const parts = raw.split(":").map((x) => Number(x));
    if (parts.every((n) => Number.isFinite(n))) {
      if (parts.length === 2) return parts[0] * 60 + parts[1];
      if (parts.length === 3) return parts[0] * 3600 + parts[1] * 60 + parts[2];
    }
  }
  return 0;
}

async function httpJson(url, opts = {}) {
  const resp = await univox.http.request({
    url,
    method: opts.method || "GET",
    headers: {
      ...buildHeaders(opts.referer, opts.origin),
      ...(opts.headers || {}),
    },
    body: opts.body,
    follow_redirects: opts.follow_redirects !== false,
    timeout_ms: opts.timeout_ms || 15000,
  });
  if (resp.set_cookies && resp.set_cookies.length > 0) {
    applySetCookies(resp.set_cookies);
  }
  let json;
  try {
    json = JSON.parse(resp.body);
  } catch (e) {
    throw new Error(`Invalid JSON (HTTP ${resp.status}): ${String(e)}`);
  }
  return { resp, json };
}

async function ensureBuvid(forceRefresh = false) {
  const cookies = getCookiesMap();
  if (!forceRefresh && cookies.buvid3 && cookies.buvid4 && cookies.b_nut) {
    return cookies;
  }
  // Visit www.bilibili.com so Bilibili sets paired buvid3 + b_nut cookies
  // required by search/type risk control; HEAD is lightweight and falls back
  // to GET if b_nut was not emitted.
  if (forceRefresh || !cookies.buvid3 || !cookies.b_nut) {
    try {
      const headResp = await univox.http.request({
        url: "https://www.bilibili.com/",
        method: "HEAD",
        headers: { "User-Agent": USER_AGENT },
        timeout_ms: 10000,
      });
      applySetCookies(headResp.set_cookies);
      const afterHead = getCookiesMap();
      if (!afterHead.b_nut) {
        const getResp = await univox.http.request({
          url: "https://www.bilibili.com/",
          method: "GET",
          headers: {
            "User-Agent": USER_AGENT,
            Accept: "text/html,application/xhtml+xml,*/*;q=0.8",
          },
          timeout_ms: 10000,
        });
        applySetCookies(getResp.set_cookies);
      }
    } catch (err) {
      univox.log("warn", `homepage buvid/b_nut init skipped: ${String(err)}`);
    }
  }

  const afterHome = getCookiesMap();
  if (forceRefresh || !afterHome.buvid4 || !afterHome.buvid3) {
    try {
      const { json } = await httpJson(
        "https://api.bilibili.com/x/frontend/finger/spi",
      );
      if (json && json.code === 0 && json.data) {
        const next = getCookiesMap();
        // Preserve homepage buvid3 paired with b_nut when present.
        if (!next.buvid3 && json.data.b_3) next.buvid3 = json.data.b_3;
        if (json.data.b_4) next.buvid4 = json.data.b_4;
        saveCookiesMap(next);
        return next;
      }
    } catch (err) {
      univox.log("warn", `finger/spi skipped: ${String(err)}`);
    }
  }
  return getCookiesMap();
}

async function fetchNav() {
  await ensureBuvid();
  const { json } = await httpJson("https://api.bilibili.com/x/web-interface/nav");
  if (!json || typeof json !== "object") {
    throw new Error("Invalid nav response");
  }
  const data = json.data || {};
  if (data.wbi_img && data.wbi_img.img_url && data.wbi_img.sub_url) {
    saveStoredWbi({
      img_key: wbi.extractKeyFromUrl(data.wbi_img.img_url),
      sub_key: wbi.extractKeyFromUrl(data.wbi_img.sub_url),
      ts: Date.now(),
    });
  }
  if (json.code === 0 && data.isLogin) {
    const user = {
      isLogin: true,
      mid: Number(data.mid) || 0,
      uname: String(data.uname || ""),
      face: normalizeCoverUrl(String(data.face || "")),
      vipStatus: Number(data.vipStatus) || 0,
      vipLabel:
        data.vip_label && data.vip_label.text
          ? String(data.vip_label.text)
          : Number(data.vipStatus) === 1
            ? "大会员"
            : "",
    };
    saveStoredUser(user);
    return user;
  }
  saveStoredUser(null);
  return null;
}

async function ensureWbiKeys(forceRefresh = false) {
  const cached = getStoredWbi();
  const ageMs = cached && cached.ts ? Date.now() - Number(cached.ts) : Infinity;
  if (!forceRefresh && cached && cached.img_key && cached.sub_key && ageMs < 12 * 3600 * 1000) {
    return cached;
  }
  await fetchNav();
  const fresh = getStoredWbi();
  if (!fresh || !fresh.img_key || !fresh.sub_key) {
    throw new Error("Failed to obtain WBI signing keys");
  }
  return fresh;
}

async function wbiGet(path, params, referer, origin) {
  await ensureBuvid();
  for (let attempt = 0; attempt < 2; attempt += 1) {
    const keys = await ensureWbiKeys(attempt > 0);
    const qs = wbi.signWbiParams(params, keys.img_key, keys.sub_key);
    const url = `https://api.bilibili.com${path}?${qs}`;
    const { json } = await httpJson(url, { referer, origin });
    if (json && json.code === -352 && attempt === 0) {
      continue;
    }
    if (!json || json.code !== 0) {
      const code = json ? json.code : "unknown";
      const msg = (json && json.message) || `Bilibili API error (${code})`;
      throw new Error(`${msg} [${code}]`);
    }
    return json.data;
  }
  throw new Error("WBI request failed after retry");
}

async function apiGet(path, params, referer) {
  await ensureBuvid();
  const qs = encodeQuery(params);
  const url = qs
    ? `https://api.bilibili.com${path}?${qs}`
    : `https://api.bilibili.com${path}`;
  const { json } = await httpJson(url, { referer });
  if (!json || json.code !== 0) {
    const code = json ? json.code : "unknown";
    const msg = (json && json.message) || `Bilibili API error (${code})`;
    throw new Error(`${msg} [${code}]`);
  }
  return json.data;
}

async function generateQrCode() {
  await ensureBuvid();
  const { json } = await httpJson(
    "https://passport.bilibili.com/x/passport-login/web/qrcode/generate",
  );
  if (!json || json.code !== 0 || !json.data) {
    throw new Error((json && json.message) || "Failed to generate QR code");
  }
  return {
    url: String(json.data.url || ""),
    qrcode_key: String(json.data.qrcode_key || ""),
  };
}

async function pollQrCode(qrcodeKey) {
  const qs = encodeQuery({ qrcode_key: qrcodeKey });
  const { json } = await httpJson(
    `https://passport.bilibili.com/x/passport-login/web/qrcode/poll?${qs}`,
  );
  if (!json || json.code !== 0 || !json.data) {
    throw new Error((json && json.message) || "QR poll failed");
  }
  const data = json.data;
  const code = Number(data.code);
  if (code === 0) {
    if (data.refresh_token) {
      univox.storage.set("refresh_token", String(data.refresh_token));
    }
    // Extract fallback query cookies from data.url if Set-Cookie missed any
    if (typeof data.url === "string" && data.url.includes("?")) {
      const q = data.url.split("?")[1] || "";
      const cookies = getCookiesMap();
      for (const pair of q.split("&")) {
        const eq = pair.indexOf("=");
        if (eq > 0) {
          const k = decodeURIComponent(pair.slice(0, eq));
          const v = decodeURIComponent(pair.slice(eq + 1));
          if (["SESSDATA", "bili_jct", "DedeUserID", "DedeUserID__ckMd5", "sid"].includes(k)) {
            cookies[k] = v;
          }
        }
      }
      saveCookiesMap(cookies);
    }
    const user = await fetchNav();
    return { status: "success", message: "Logged in", user };
  }
  if (code === 86038) {
    return { status: "expired", message: "QR code expired" };
  }
  if (code === 86090) {
    return { status: "scanned", message: "Scanned — confirm in Bilibili app" };
  }
  return { status: "waiting", message: "Waiting for scan" };
}

async function importCookieString(raw) {
  const trimmed = String(raw || "").trim();
  if (!trimmed) {
    throw new Error("Cookie string is empty");
  }
  const cookies = getCookiesMap();
  if (!trimmed.includes("=") && trimmed.length > 16) {
    cookies.SESSDATA = trimmed;
  } else {
    for (const seg of trimmed.split(";")) {
      const eq = seg.indexOf("=");
      if (eq <= 0) continue;
      const k = seg.slice(0, eq).trim();
      const v = seg.slice(eq + 1).trim();
      if (k && v) {
        cookies[k] = v;
      }
    }
  }
  if (!cookies.SESSDATA) {
    throw new Error("Missing SESSDATA in cookie input");
  }
  saveCookiesMap(cookies);
  const user = await fetchNav();
  if (!user) {
    throw new Error("Cookie invalid or expired (not logged in)");
  }
  return user;
}

async function logout() {
  const cookies = getCookiesMap();
  const csrf = cookies.bili_jct || "";
  if (csrf) {
    try {
      await univox.http.request({
        url: "https://passport.bilibili.com/login/exit/v2",
        method: "POST",
        headers: {
          ...buildHeaders(),
          "Content-Type": "application/x-www-form-urlencoded",
        },
        body: `biliCSRF=${wbi.encodeRfc3986(csrf)}`,
      });
    } catch (err) {
      univox.log("warn", `logout request failed: ${String(err)}`);
    }
  }
  const preserved = {};
  if (cookies.buvid3) preserved.buvid3 = cookies.buvid3;
  if (cookies.buvid4) preserved.buvid4 = cookies.buvid4;
  if (cookies.b_nut) preserved.b_nut = cookies.b_nut;
  saveCookiesMap(preserved);
  saveStoredUser(null);
  univox.storage.remove("refresh_token");
}

function extractPageParam(url) {
  const m = String(url).match(/[?&]p=(\d+)/i);
  if (!m) return null;
  const p = Number(m[1]);
  return Number.isFinite(p) && p >= 1 ? Math.floor(p) : null;
}

function parseInput(raw) {
  const s = String(raw || "").trim();
  if (!s) return { kind: "empty" };

  const shortMatch = s.match(/https?:\/\/b23\.tv\/[0-9A-Za-z]+/i);
  if (shortMatch) {
    return { kind: "short_url", url: shortMatch[0] };
  }

  const page = extractPageParam(s);
  const bvMatch = s.match(/BV[0-9A-Za-z]{10}/);
  if (bvMatch) {
    return { kind: "video", bvid: bvMatch[0], page };
  }

  const avMatch = s.match(/(?:^|\/|\b)av(\d+)/i);
  if (avMatch) {
    return { kind: "video", aid: Number(avMatch[1]), page };
  }

  return { kind: "search", keyword: s };
}

async function resolveShortUrl(shortUrl) {
  const resp = await univox.http.request({
    url: shortUrl,
    method: "GET",
    headers: buildHeaders(),
    follow_redirects: false,
    timeout_ms: 10000,
  });
  const loc =
    (resp.headers && (resp.headers.location || resp.headers.Location)) || resp.url || "";
  if (!loc) {
    throw new Error("Short URL did not return a redirect target");
  }
  const parsed = parseInput(loc);
  if (parsed.kind !== "video") {
    throw new Error(`Unsupported target from short URL: ${loc}`);
  }
  return parsed;
}

async function getVideoDetail({ bvid, aid }) {
  const params = bvid ? { bvid } : { aid };
  const ref = bvid ? `https://www.bilibili.com/video/${bvid}` : DEFAULT_REFERER;
  const d = await wbiGet("/x/web-interface/wbi/view", params, ref);

  const pages = Array.isArray(d.pages)
    ? d.pages.map((p, i) => ({
        cid: Number(p.cid) || 0,
        page: Number(p.page) || i + 1,
        part_title: String(p.part || `P${i + 1}`),
        duration_secs: Number(p.duration) || 0,
      }))
    : [];

  let seasonTitle = "";
  const seasonEpisodes = [];
  if (d.ugc_season && Array.isArray(d.ugc_season.sections)) {
    seasonTitle = String(d.ugc_season.title || "");
    for (const sec of d.ugc_season.sections) {
      if (!Array.isArray(sec.episodes)) continue;
      for (const ep of sec.episodes) {
        const arc = ep.arc || {};
        const epPage = ep.page || {};
        seasonEpisodes.push({
          aid: Number(ep.aid || arc.aid) || 0,
          bvid: String(ep.bvid || ""),
          cid: Number(ep.cid || epPage.cid) || 0,
          title: String(ep.title || arc.title || ""),
          duration_secs: Number(arc.duration || epPage.duration) || 0,
          cover: normalizeCoverUrl(String(arc.pic || "")),
        });
      }
    }
  }

  return {
    bvid: String(d.bvid || ""),
    aid: Number(d.aid) || 0,
    title: String(d.title || ""),
    desc: String(d.desc || ""),
    cover: normalizeCoverUrl(String(d.pic || "")),
    author: d.owner ? String(d.owner.name || "") : "",
    author_face: d.owner ? normalizeCoverUrl(String(d.owner.face || "")) : "",
    duration_secs: Number(d.duration) || 0,
    pages,
    season_title: seasonTitle,
    season_episodes: seasonEpisodes,
  };
}

async function searchVideos(keyword, page = 1) {
  const referer = `https://search.bilibili.com/all?keyword=${wbi.encodeRfc3986(keyword)}`;
  const origin = "https://search.bilibili.com";
  let d = null;
  for (let attempt = 0; attempt < 2; attempt += 1) {
    d = await wbiGet(
      "/x/web-interface/wbi/search/type",
      {
        search_type: "video",
        keyword,
        page,
        page_size: 20,
      },
      referer,
      origin,
    );
    if (d && d.v_voucher && !Array.isArray(d.result)) {
      if (attempt === 0) {
        await ensureBuvid(true);
        continue;
      }
      throw new Error(
        "触发 B 站搜索风控 (v_voucher)，请稍后重试、登录账号或直接粘贴 BV 号",
      );
    }
    break;
  }
  const list = Array.isArray(d && d.result) ? d.result : [];
  return {
    items: list
      .filter((r) => r && r.bvid)
      .map((r) => ({
        bvid: String(r.bvid || ""),
        aid: Number(r.aid) || 0,
        title: stripSearchHtml(String(r.title || "")),
        cover: normalizeCoverUrl(String(r.pic || "")),
        author: String(r.author || ""),
        duration_secs: parseDurationToSeconds(r.duration),
      })),
    has_more: page < (Number(d && d.numPages) || 1),
  };
}

async function getFavFolders(mid) {
  const d = await apiGet("/x/v3/fav/folder/created/list-all", { up_mid: mid });
  const list = Array.isArray(d && d.list) ? d.list : [];
  return list.map((f) => ({
    id: String(f.id || ""),
    title: String(f.title || ""),
    media_count: Number(f.media_count) || 0,
  }));
}

async function getFavResources(mediaId, page = 1) {
  const d = await apiGet("/x/v3/fav/resource/list", {
    media_id: mediaId,
    pn: page,
    ps: 20,
    platform: "web",
  });
  const list = Array.isArray(d && d.medias) ? d.medias : [];
  return {
    items: list
      .filter((m) => m && m.bvid && Number(m.attr) !== 9)
      .map((m) => ({
        bvid: String(m.bvid || ""),
        aid: Number(m.id) || 0,
        title: String(m.title || ""),
        cover: normalizeCoverUrl(String(m.cover || "")),
        author: m.upper ? String(m.upper.name || "") : "",
        duration_secs: Number(m.duration) || 0,
      })),
    has_more: Boolean(d && d.has_more),
  };
}

async function getWatchLater() {
  const d = await apiGet("/x/v2/history/toview/web", {});
  const list = Array.isArray(d && d.list) ? d.list : [];
  return list
    .filter((v) => v && v.bvid)
    .map((v) => ({
      bvid: String(v.bvid || ""),
      aid: Number(v.aid) || 0,
      title: String(v.title || ""),
      cover: normalizeCoverUrl(String(v.pic || "")),
      author: v.owner ? String(v.owner.name || "") : "",
      duration_secs: Number(v.duration) || 0,
    }));
}

async function getHistory(cursor) {
  const params = { type: "archive", ps: 20 };
  if (cursor && cursor.max) {
    params.max = cursor.max;
    params.view_at = cursor.view_at;
    params.business = cursor.business || "archive";
  }
  const d = await apiGet("/x/web-interface/history/cursor", params);
  const list = Array.isArray(d && d.list) ? d.list : [];
  const nextCursor = d && d.cursor ? d.cursor : {};
  return {
    items: list
      .filter((h) => h && h.history && h.history.bvid)
      .map((h) => ({
        bvid: String(h.history.bvid || ""),
        aid: Number(h.history.oid) || 0,
        title: String(h.title || ""),
        cover: normalizeCoverUrl(String(h.cover || "")),
        author: String(h.author_name || ""),
        duration_secs: Number(h.duration) || 0,
      })),
    next_cursor:
      nextCursor.max && Number(nextCursor.max) > 0
        ? {
            max: Number(nextCursor.max),
            view_at: Number(nextCursor.view_at) || 0,
            business: String(nextCursor.business || "archive"),
          }
        : null,
  };
}

function collectStreamUrls(track) {
  const urls = [];
  const primary = track.baseUrl || track.base_url || track.url;
  if (typeof primary === "string" && primary) {
    urls.push(primary);
  }
  const backups = track.backupUrl || track.backup_url;
  if (Array.isArray(backups)) {
    for (const u of backups) {
      if (typeof u === "string" && u && !urls.includes(u)) {
        urls.push(u);
      }
    }
  }
  return urls;
}

async function getPlayUrl(bvid, cid, preferredQn = 80) {
  const referer = `https://www.bilibili.com/video/${bvid}`;
  const d = await wbiGet(
    "/x/player/wbi/playurl",
    {
      bvid,
      cid,
      qn: preferredQn,
      fnval: 16,
      fnver: 0,
      fourk: 1,
    },
    referer,
  );

  const headers = {
    Referer: referer,
    "User-Agent": USER_AGENT,
  };
  const cookieStr = formatCookieHeader(getCookiesMap());
  if (cookieStr) {
    headers.Cookie = cookieStr;
  }

  const dash = d && d.dash;
  if (dash && Array.isArray(dash.video) && dash.video.length > 0) {
    const avcVideos = dash.video.filter((v) => Number(v.codecid) === 7);
    const pool = avcVideos.length > 0 ? avcVideos : [];
    if (pool.length > 0) {
      const sortedDesc = [...pool].sort((a, b) => Number(b.id) - Number(a.id));
      const pickedVideo =
        sortedDesc.find((v) => Number(v.id) <= preferredQn) ||
        sortedDesc[sortedDesc.length - 1];

      const audios = Array.isArray(dash.audio) ? dash.audio : [];
      const aacAudios = audios.filter(
        (a) =>
          AUDIO_PRIORITY.includes(Number(a.id)) ||
          (typeof a.codecs === "string" && a.codecs.startsWith("mp4a")),
      );
      aacAudios.sort((a, b) => {
        const ia = AUDIO_PRIORITY.indexOf(Number(a.id));
        const ib = AUDIO_PRIORITY.indexOf(Number(b.id));
        if (ia >= 0 && ib >= 0) return ia - ib;
        if (ia >= 0) return -1;
        if (ib >= 0) return 1;
        return Number(b.bandwidth || 0) - Number(a.bandwidth || 0);
      });

      const videoUrls = collectStreamUrls(pickedVideo);
      const audioUrls = aacAudios.length > 0 ? collectStreamUrls(aacAudios[0]) : [];
      if (videoUrls.length > 0 && audioUrls.length > 0) {
        const qn = Number(pickedVideo.id) || preferredQn;
        return {
          video_urls: videoUrls,
          audio_urls: audioUrls,
          qn,
          quality_label: QUALITY_LABELS[qn] || `${qn}P`,
          duration_ms: (Number(dash.duration) || 0) * 1000,
          headers,
        };
      }
    }
  }

  // Fallback to progressive durl MP4 (fnval=1) if AVC DASH was unavailable.
  const durlResp = await wbiGet(
    "/x/player/wbi/playurl",
    { bvid, cid, qn: preferredQn, fnval: 1, fnver: 0 },
    referer,
  );
  if (durlResp && Array.isArray(durlResp.durl) && durlResp.durl.length > 0) {
    const first = durlResp.durl[0];
    const urls = collectStreamUrls(first);
    if (urls.length > 0) {
      const qn = Number(durlResp.quality) || preferredQn;
      return {
        video_urls: urls,
        audio_urls: [],
        qn,
        quality_label: QUALITY_LABELS[qn] || `${qn}P`,
        duration_ms: Number(first.length) || 0,
        headers,
      };
    }
  }

  throw new Error("No compatible H.264/AVC or MP4 stream available for this video");
}

module.exports = {
  USER_AGENT,
  DEFAULT_REFERER,
  QUALITY_LABELS,
  getCookiesMap,
  saveCookiesMap,
  getStoredUser,
  saveStoredUser,
  ensureBuvid,
  fetchNav,
  generateQrCode,
  pollQrCode,
  importCookieString,
  logout,
  parseInput,
  resolveShortUrl,
  getVideoDetail,
  searchVideos,
  getFavFolders,
  getFavResources,
  getWatchLater,
  getHistory,
  getPlayUrl,
};
