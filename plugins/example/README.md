# Example Plugin (`univox.example`)

This is a reference multi-file JavaScript plugin for Univox. It runs inside the
sandboxed QuickJS-NG runtime (`native/src/plugin/js_runtime.rs`) and stays
100% offline/deterministic by default so automated tests and manual exploration
do not depend on external servers.

## Directory Layout

```text
plugins/example/
├── manifest.json   # Plugin metadata, permissions, commands, menus, settings
├── main.js         # Entry script registering lifecycle, command, and UI hooks
├── helpers.js      # Pure helper module loaded with univox.require("./helpers.js")
├── ui.js           # Declarative panel spec builder loaded with univox.require("./ui.js")
└── README.md       # Documentation (excluded from .univoxplugin archives)
```

When packaged, runtime data written via `univox.storage` is stored under
`data/storage.json` inside the plugin directory.

## `manifest.json` Schema (`schema_version: 1`)

| Field | Description |
| --- | --- |
| `schema_version` | Must be `1`. |
| `id` | Unique lowercase identifier matching `^[a-z0-9][a-z0-9._-]{1,63}$` (e.g. `univox.example`). |
| `name`, `version`, `author`, `description` | Display metadata shown in the plugin manager. |
| `entry` | Relative path to the entry `.js` file (no `..` or absolute paths). |
| `protocols` | Non-empty list of supported protocols (e.g. `["*"]`, `["ts3"]`, `["voxcore"]`). |
| `permissions` | Capability grants: `events.read`, `chat.send`, `commands`, `moderation`, `notifications`, `audio.sfx`, `audio.inject`, `audio.dsp`, `storage`, `network`, `rtmp.publish`. |
| `allowed_hosts` | Host allowlist for `univox.http.request` (exact host or wildcard like `*.example.org`, lowercase, no scheme/path/port). Redirects are checked against the same allowlist. |
| `panel_action` | Action ID invoked when opening the plugin's panel from the plugin list (`"open_panel"`). |
| `toolbar_actions` | Toolbar buttons (`{ id, label, icon, protocols?, requires_capability? }`). |
| `channel_menu` | Channel context menu entries (same shape as `toolbar_actions`). |
| `client_menu` | Client context menu entries (same shape as `toolbar_actions`). |
| `commands` | Slash commands (`{ name, usage, description, protocols?, requires_capability? }`). |
| `settings` | User-configurable fields rendered automatically by Univox (`bool`, `slider`, `text`, `select`, `file`). |

### Protocol and Capability Gating

Individual entries in `commands`, `toolbar_actions`, `channel_menu`, and
`client_menu` may optionally specify:

- `protocols`: restrict the contribution to specific backends (default `["*"]`).
- `requires_capability`: hide the contribution unless the active backend exposes
  that capability.
  - `ts3`: `voice`, `chat`, `poke`, `file_transfer`, `permissions`, `privilege_key`
  - `voxcore`: `voice`, `chat`, `poke`, `file_transfer`, `permissions`, `rtmp_stream`

Icon names in manifests and panel specs resolve statically through
`lib/plugins/ui/plugin_icon_resolver.dart` (unknown names fall back to
`extension`).

## `univox.*` APIs Used

- **`univox.plugin`**: `{ id, version }` metadata for the loaded plugin.
- **`univox.require(relPath)`**: sandboxed CommonJS loader (`module.exports` / `exports`) restricted to `.js` files inside the plugin directory, with caching and cycle detection.
- **`univox.on(event, fn)`**: registers handlers for `connected`, `disconnected`, `config_changed`, `command`, `ui_action`, `ui_event`, and `unload`.
- **`univox.config`**: `get(key)` and `all()` for reading manifest-defined settings.
- **`univox.storage`**: `get(key)`, `set(key, value)`, `remove(key)`, `clear()`, and `keys()` (requires `storage` permission; 2 MiB JSON limit).
- **`univox.crypto`**: `md5(str)`, `sha256(str)`, and `hmac_sha256(key, msg)` returning lowercase hex digests.
- **`univox.state`**: read-only snapshot (`connected()`, `protocol()`, `capabilities()`, `has_capability(cap)`, `server_name()`, `own_client_id()`, `own_channel_id()`, `channels()`, `clients()`).
- **`univox.chat`**: `system_message(conversation, msg)` (requires `chat.send` or `commands`), plus `send_channel`/`send_server`/`send_private` (requires `chat.send`).
- **`univox.toast(msg)` / `univox.notify(title, body)`**: rate-limited notifications (requires `notifications` permission).
- **`univox.ui`**: `open_panel(spec)`, `update_panel(spec)`, `close_panel()`, `copy_text(text)`, and `open_url(url)` for driving `PluginPanelScreen`.
- **`univox.log(level, msg)`**: writes entries viewable in the plugin log drawer.
- **`univox.http.request(opts)`**: Promise-based HTTP client (requires `network` permission and matching `allowed_hosts`). Documented in `main.js`; intentionally not called by default.

## Declarative Panel Events (`ui_event`)

`PluginPanelScreen` emits the following `ui_event` payloads handled in `main.js`:

- Tab switch: `{ event_type: "tab_change", id: "notes" | "about" }`
- `search_bar` submit: `{ event_type: "submit", id: "add_note", value: "<text>" }`
- Header action button click: `{ event_type: "click", id: "clear_notes" }`
- Item tap: `{ event_type: "item_tap", id: "<note_id>" }`
- Item trailing action tap: `{ event_type: "item_action", id: "<note_id>", action_id: "delete" }`
- Panel disposed/closed: `{ event_type: "panel_closed" }`

## Packaging and Importing

From the repository root, package this directory into a `.univoxplugin` zip
archive:

```bash
python3 plugins/pack_plugin.py example
# -> plugins/dist/univox.example.univoxplugin
```

`pack_plugin.py` excludes Markdown files (`*.md`) and dotfiles, preserving the
relative layout of `manifest.json`, `main.js`, `helpers.js`, and `ui.js`.

To install it in Univox:

1. Open **Settings -> Plugins**.
2. Choose **Import plugin** and select `plugins/dist/univox.example.univoxplugin`.
3. Review the declared permissions, protocols, and `allowed_hosts`, then confirm install.
4. Enable **Example Plugin**, click **Example** in the toolbar (or run `/example`), and try `/example note hello univox`, `/example count`, and `/example reset`.
