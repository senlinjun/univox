// WBI signing helpers following bilibili-API-collect specification.

const MIXIN_KEY_ENC_TAB = [
  46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35,
  27, 43, 5, 49, 33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13,
  37, 48, 7, 16, 24, 55, 40, 61, 26, 17, 0, 1, 60, 51, 30, 4,
  22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11, 36, 20, 34, 44, 52,
];

const UNSAFE_CHARS_RE = /[!'()*]/g;

function extractKeyFromUrl(url) {
  if (typeof url !== "string" || url.length === 0) return "";
  const slash = url.lastIndexOf("/");
  const file = slash >= 0 ? url.slice(slash + 1) : url;
  const dot = file.lastIndexOf(".");
  return dot > 0 ? file.slice(0, dot) : file;
}

function getMixinKey(imgKey, subKey) {
  const orig = `${imgKey || ""}${subKey || ""}`;
  let out = "";
  for (let i = 0; i < MIXIN_KEY_ENC_TAB.length; i += 1) {
    const idx = MIXIN_KEY_ENC_TAB[i];
    if (idx < orig.length) {
      out += orig.charAt(idx);
    }
  }
  return out.slice(0, 32);
}

function encodeRfc3986(value) {
  return encodeURIComponent(String(value)).replace(
    /[!'()*]/g,
    (ch) => `%${ch.charCodeAt(0).toString(16).toUpperCase()}`,
  );
}

function signWbiParams(params, imgKey, subKey, nowSec) {
  const mixinKey = getMixinKey(imgKey, subKey);
  const wts =
    typeof nowSec === "number" && Number.isFinite(nowSec)
      ? Math.floor(nowSec)
      : Math.floor(Date.now() / 1000);

  const signed = {};
  if (params && typeof params === "object") {
    for (const key of Object.keys(params)) {
      const v = params[key];
      if (v === undefined || v === null) continue;
      signed[key] = String(v).replace(UNSAFE_CHARS_RE, "");
    }
  }
  signed.wts = String(wts);

  const sortedKeys = Object.keys(signed).sort();
  const query = sortedKeys
    .map((k) => `${encodeRfc3986(k)}=${encodeRfc3986(signed[k])}`)
    .join("&");

  const wRid = univox.crypto.md5(query + mixinKey);
  return `${query}&w_rid=${wRid}`;
}

module.exports = {
  MIXIN_KEY_ENC_TAB,
  extractKeyFromUrl,
  getMixinKey,
  encodeRfc3986,
  signWbiParams,
};
