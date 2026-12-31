// Pure helper functions shared by the Example Plugin.
// Loaded via univox.require("./helpers.js").

const DEFAULT_MAX_NOTES = 10;
const MIN_MAX_NOTES = 1;
const MAX_MAX_NOTES = 50;

function parseCommand(rawArgs) {
  const raw = typeof rawArgs === "string" ? rawArgs.trim() : "";
  if (raw === "" || raw.toLowerCase() === "panel") {
    return { action: "panel" };
  }

  const lower = raw.toLowerCase();
  if (lower === "count") {
    return { action: "count" };
  }
  if (lower === "reset") {
    return { action: "reset" };
  }

  const match = raw.match(/^note\s+([\s\S]+)$/i);
  if (match) {
    const text = match[1].trim();
    if (text.length > 0) {
      return { action: "note", text: text };
    }
  }

  return { action: "help", raw: raw };
}

function digestNote(text) {
  return univox.crypto.sha256(String(text)).slice(0, 12).toLowerCase();
}

function formatNote(note, mode) {
  const id = note && note.id !== undefined ? note.id : "?";
  const text = note && typeof note.text === "string" ? note.text : "";
  const digest =
    note && typeof note.digest === "string" && note.digest.length > 0
      ? note.digest
      : digestNote(text);

  if (mode === "compact") {
    return "#" + id + " " + text;
  }
  return "#" + id + " " + text + " [" + digest + "]";
}

function clampMaxNotes(value) {
  const num = Number(value);
  if (!Number.isFinite(num)) {
    return DEFAULT_MAX_NOTES;
  }
  const rounded = Math.round(num);
  if (rounded < MIN_MAX_NOTES) return MIN_MAX_NOTES;
  if (rounded > MAX_MAX_NOTES) return MAX_MAX_NOTES;
  return rounded;
}

module.exports = {
  parseCommand: parseCommand,
  digestNote: digestNote,
  formatNote: formatNote,
  clampMaxNotes: clampMaxNotes,
};
