# Bilibili Streamer (`bilibili.streamer`)

Third-party JavaScript plugin for **Univox** (VoxCore RTMP servers), implementing the Web API specification from [`pskdje/bilibili-API-collect`](https://github.com/pskdje/bilibili-API-collect).

## Features
- **Login**: Web QR Code login (`qrcode/generate` + `qrcode/poll`), Android-friendly deep link / copy URL fallback, Cookie import, account profile via `/x/web-interface/nav`, and logout via `/login/exit/v2`.
- **WBI Signing & Anti-Bot**: Full `mixinKeyEncTab` WBI `w_rid`/`wts` signing and `buvid3`/`buvid4` fingerprint initialization (`x/frontend/finger/spi`).
- **Browse & Lookup**: Direct `BV` / `av` / `bilibili.com` (with `?p=N`) / `b23.tv` short URLs, keyword search, and logged-in Favorites, Watch Later, and History.
- **Channel Streaming & Auto-Next P**: Streams H.264/AVC + AAC DASH `.m4s` directly to the VoxCore channel over RTMP and switches seamlessly across multi-P (`pages`) or collection (`ugc_season`) items without dropping viewers.

## Build & Install
```bash
python3 plugins/pack_plugin.py bilibili
```
Import `plugins/dist/bilibili.streamer.univoxplugin` in **Univox → Plugins → `+` (Import plugin)**.
