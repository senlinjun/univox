// Reference multi-file plugin for Univox.
//
// Network access note:
// This plugin declares the "network" permission and allowed_hosts
// ["api.example.com", "*.example.org"] in manifest.json to illustrate the
// allowlist contract, but intentionally performs NO live HTTP requests on load
// or inside hooks so automated checks stay offline and deterministic.
//
// Example usage when making a real request:
//   univox.http.request({
//     url: "https://api.example.com/status",
//     method: "GET",
//     timeout_ms: 10000,
//   }).then((resp) => {
//     if (resp.ok) univox.log("info", "status: " + resp.status);
//   }).catch((err) => {
//     univox.log("warn", "request failed: " + String(err));
//   });

const helpers = univox.require("./helpers.js");
const ui = univox.require("./ui.js");

const STORAGE_NOTES_KEY = "notes";
const STORAGE_NEXT_ID_KEY = "next_id";

function loadNotes() {
  const stored = univox.storage.get(STORAGE_NOTES_KEY);
  if (!Array.isArray(stored)) {
    return [];
  }
  const out = [];
  for (let i = 0; i < stored.length; i += 1) {
    const item = stored[i];
    if (
      item &&
      typeof item === "object" &&
      typeof item.text === "string" &&
      item.text.trim().length > 0
    ) {
      const id = Number(item.id);
      out.push({
        id: Number.isFinite(id) && id > 0 ? Math.floor(id) : i + 1,
        text: item.text.trim(),
        digest:
          typeof item.digest === "string" && item.digest.length > 0
            ? item.digest
            : helpers.digestNote(item.text.trim()),
      });
    }
  }
  return out;
}

function loadNextId(notes) {
  const stored = Number(univox.storage.get(STORAGE_NEXT_ID_KEY));
  if (Number.isFinite(stored) && stored >= 1) {
    return Math.floor(stored);
  }
  let maxId = 0;
  for (let i = 0; i < notes.length; i += 1) {
    if (notes[i].id > maxId) {
      maxId = notes[i].id;
    }
  }
  return maxId + 1;
}

function getConfig() {
  const greeting = univox.config.get("greeting");
  const showToast = univox.config.get("show_toast");
  const displayMode = univox.config.get("display_mode");
  const maxNotes = univox.config.get("max_notes");
  return {
    greeting:
      typeof greeting === "string" && greeting.trim().length > 0
        ? greeting.trim()
        : "Hello",
    showToast: typeof showToast === "boolean" ? showToast : true,
    displayMode: displayMode === "compact" ? "compact" : "detailed",
    maxNotes: helpers.clampMaxNotes(maxNotes),
  };
}

let notes = loadNotes();
let nextId = loadNextId(notes);
let panelOpen = false;
let activeTab = "notes";
let selectedId = "";
let connected = Boolean(univox.state.connected());
let lastServer = String(univox.state.server_name() || "");

function persistState() {
  univox.storage.set(STORAGE_NOTES_KEY, notes);
  univox.storage.set(STORAGE_NEXT_ID_KEY, nextId);
}

function maybeToast(message) {
  if (getConfig().showToast) {
    univox.toast(message);
  }
}

function buildCurrentPanelSpec() {
  const cfg = getConfig();
  return ui.buildPanelSpec({
    notes: notes,
    activeTab: activeTab,
    selectedId: selectedId,
    connected: connected,
    lastServer: lastServer,
    protocol: String(univox.state.protocol() || ""),
    greeting: cfg.greeting,
    showToast: cfg.showToast,
    displayMode: cfg.displayMode,
    maxNotes: cfg.maxNotes,
  });
}

function openPanel() {
  panelOpen = true;
  univox.ui.open_panel(buildCurrentPanelSpec());
}

function updatePanel() {
  if (!panelOpen) return;
  univox.ui.update_panel(buildCurrentPanelSpec());
}

function trimNotesToLimit(maxNotes) {
  if (notes.length > maxNotes) {
    notes = notes.slice(0, maxNotes);
    return true;
  }
  return false;
}

function addNote(rawText) {
  const text = typeof rawText === "string" ? rawText.trim() : "";
  if (!text) return null;

  const cfg = getConfig();
  const note = {
    id: nextId,
    text: text,
    digest: helpers.digestNote(text),
  };
  nextId += 1;
  notes = [note].concat(notes);
  trimNotesToLimit(cfg.maxNotes);
  persistState();
  return note;
}

function resetNotes() {
  notes = [];
  nextId = 1;
  selectedId = "";
  persistState();
}

function deleteNoteById(targetId) {
  const idStr = String(targetId || "");
  const next = notes.filter(function (n) {
    return String(n.id) !== idStr;
  });
  if (next.length === notes.length) return false;
  notes = next;
  if (selectedId === idStr) {
    selectedId = "";
  }
  persistState();
  return true;
}

function findNoteById(targetId) {
  const idStr = String(targetId || "");
  for (let i = 0; i < notes.length; i += 1) {
    if (String(notes[i].id) === idStr) {
      return notes[i];
    }
  }
  return null;
}

function findChannelName(channelId) {
  const channels = univox.state.channels();
  if (!Array.isArray(channels)) return "";
  for (let i = 0; i < channels.length; i += 1) {
    if (Number(channels[i].id) === Number(channelId)) {
      return String(channels[i].name || "");
    }
  }
  return "";
}

function findClientName(clientId) {
  const clients = univox.state.clients();
  if (!Array.isArray(clients)) return "";
  for (let i = 0; i < clients.length; i += 1) {
    if (Number(clients[i].id) === Number(clientId)) {
      return String(clients[i].nickname || clients[i].name || "");
    }
  }
  return "";
}

univox.on("connected", function (payload) {
  connected = true;
  const info = payload && typeof payload === "object" ? payload : {};
  lastServer = String(info.server_name || univox.state.server_name() || "");
  univox.log("info", "Connected" + (lastServer ? " to " + lastServer : ""));
  maybeToast(
    "Example Plugin ready" + (lastServer ? " (" + lastServer + ")" : "")
  );
  updatePanel();
});

univox.on("disconnected", function () {
  connected = false;
  univox.log("info", "Disconnected");
  updatePanel();
});

univox.on("config_changed", function () {
  const cfg = getConfig();
  if (trimNotesToLimit(cfg.maxNotes)) {
    persistState();
  }
  univox.log(
    "info",
    "Config updated: mode=" +
      cfg.displayMode +
      ", max_notes=" +
      String(cfg.maxNotes)
  );
  updatePanel();
});

univox.on("command", function (payload) {
  const info = payload && typeof payload === "object" ? payload : {};
  if (info.command && String(info.command).toLowerCase() !== "example") {
    return false;
  }

  const conversation = String(info.conversation || "channel");
  const parsed = helpers.parseCommand(info.args || "");
  const cfg = getConfig();

  if (parsed.action === "panel") {
    openPanel();
    return true;
  }

  if (parsed.action === "count") {
    univox.chat.system_message(
      conversation,
      "Example Plugin: " +
        String(notes.length) +
        " / " +
        String(cfg.maxNotes) +
        " notes stored."
    );
    return true;
  }

  if (parsed.action === "reset") {
    resetNotes();
    univox.chat.system_message(conversation, "Example Plugin: notes cleared.");
    maybeToast("All notes cleared");
    updatePanel();
    return true;
  }

  if (parsed.action === "note") {
    const note = addNote(parsed.text);
    if (!note) return true;
    univox.chat.system_message(
      conversation,
      "Saved note: " + helpers.formatNote(note, cfg.displayMode)
    );
    maybeToast("Saved note #" + String(note.id));
    updatePanel();
    return true;
  }

  univox.chat.system_message(
    conversation,
    "Usage: /example [note <text>|count|panel|reset]"
  );
  return true;
});

univox.on("ui_action", function (payload) {
  const info = payload && typeof payload === "object" ? payload : {};
  const actionId = String(info.action_id || "");

  if (actionId === "open_panel") {
    openPanel();
    return true;
  }

  if (actionId === "inspect_channel") {
    const cid =
      info.channel_id !== undefined
        ? info.channel_id
        : univox.state.own_channel_id();
    const cname =
      String(info.channel_name || "") ||
      findChannelName(cid) ||
      "Channel " + String(cid);
    const msg = "Inspecting channel: " + cname + " (id=" + String(cid) + ")";
    univox.log("info", msg);
    univox.chat.system_message("channel", msg);
    maybeToast(msg);
    return true;
  }

  if (actionId === "greet_client") {
    const cfg = getConfig();
    const clid = info.client_id;
    const targetName =
      String(info.client_name || info.nickname || "") ||
      findClientName(clid) ||
      (clid !== undefined ? "Client " + String(clid) : "User");
    const msg = cfg.greeting + ", " + targetName + "!";
    univox.log("info", msg);
    univox.chat.system_message("channel", msg);
    maybeToast(msg);
    return true;
  }

  return false;
});

univox.on("ui_event", function (payload) {
  const ev = payload && typeof payload === "object" ? payload : {};
  const eventType = String(ev.event_type || "");
  const id = String(ev.id || "");

  if (eventType === "panel_closed") {
    panelOpen = false;
    return true;
  }

  if (eventType === "tab_change") {
    if (id === "notes" || id === "about") {
      activeTab = id;
      updatePanel();
      return true;
    }
    return false;
  }

  if (eventType === "submit" && id === "add_note") {
    const note = addNote(ev.value);
    if (note) {
      activeTab = "notes";
      maybeToast("Saved note #" + String(note.id));
      updatePanel();
    }
    return true;
  }

  if (eventType === "click" && id === "clear_notes") {
    resetNotes();
    maybeToast("All notes cleared");
    updatePanel();
    return true;
  }

  if (eventType === "item_tap") {
    const note = findNoteById(id);
    if (note) {
      selectedId = String(note.id);
      univox.ui.copy_text(note.text);
      maybeToast("Copied note #" + String(note.id));
      updatePanel();
      return true;
    }
    return false;
  }

  if (eventType === "item_action" && String(ev.action_id || "") === "delete") {
    if (deleteNoteById(id)) {
      maybeToast("Deleted note #" + id);
      updatePanel();
      return true;
    }
    return false;
  }

  return false;
});

univox.on("unload", function () {
  panelOpen = false;
  univox.log("info", "Example Plugin unloaded");
});

univox.log(
  "info",
  "Loaded " + univox.plugin.id + " v" + univox.plugin.version + " (" + String(notes.length) + " notes)"
);
