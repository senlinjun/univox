// Declarative panel builder for the Example Plugin.
// All icon names must exist in lib/plugins/ui/plugin_icon_resolver.dart.

const helpers = univox.require("./helpers.js");

function buildNotesTab(state) {
  const notes = Array.isArray(state.notes) ? state.notes : [];
  const mode = state.displayMode === "compact" ? "compact" : "detailed";
  const selectedId = state.selectedId ? String(state.selectedId) : "";

  const controls = [
    {
      type: "search_bar",
      id: "add_note",
      placeholder: "Write a note and press Add...",
      submit_label: "Add",
      value: "",
    },
  ];

  const items = notes.map(function (note) {
    const idStr = String(note.id);
    if (mode === "compact") {
      return {
        id: idStr,
        title: helpers.formatNote(note, "compact"),
        badge: note.digest || helpers.digestNote(note.text),
        active: selectedId === idStr,
        trailing_action: {
          id: "delete",
          label: "Delete",
          icon: "close",
        },
      };
    }
    return {
      id: idStr,
      title: note.text,
      subtitle: "Note #" + idStr,
      meta: String(note.text.length) + " chars",
      badge: note.digest || helpers.digestNote(note.text),
      active: selectedId === idStr,
      trailing_action: {
        id: "delete",
        label: "Delete",
        icon: "close",
      },
    };
  });

  return {
    controls: controls,
    items: items,
    empty_text: "No notes yet. Add one above or run /example note <text>.",
  };
}

function buildAboutTab(state) {
  const notes = Array.isArray(state.notes) ? state.notes : [];
  const maxNotes = helpers.clampMaxNotes(state.maxNotes);
  const mode = state.displayMode === "compact" ? "compact" : "detailed";
  const greeting =
    typeof state.greeting === "string" && state.greeting.length > 0
      ? state.greeting
      : "Hello";
  const protocol =
    typeof state.protocol === "string" && state.protocol.length > 0
      ? state.protocol
      : "disconnected";

  return {
    controls: [
      {
        type: "text",
        id: "about_intro",
        text: "Reference multi-file Univox plugin built with univox.require, persistent storage, slash commands, and declarative panel UI.",
        muted: true,
      },
    ],
    items: [
      {
        id: "about_plugin",
        title: univox.plugin.id,
        subtitle: "Version " + univox.plugin.version,
        badge: "v" + univox.plugin.version,
      },
      {
        id: "about_storage",
        title: "Storage",
        subtitle: "Persisted in plugin data/storage.json",
        meta: String(notes.length) + " / " + String(maxNotes) + " notes",
        badge: mode,
      },
      {
        id: "about_config",
        title: "Greeting & Toast",
        subtitle: 'Greeting prefix: "' + greeting + '"',
        meta: state.showToast ? "toasts on" : "toasts off",
        badge: protocol,
      },
      {
        id: "about_network",
        title: "Allowed Hosts",
        subtitle: "api.example.com, *.example.org",
        meta: "offline by default",
        badge: "network",
      },
    ],
    empty_text: "",
  };
}

function buildPanelSpec(state) {
  const notes = Array.isArray(state.notes) ? state.notes : [];
  const maxNotes = helpers.clampMaxNotes(state.maxNotes);
  const activeTab = state.activeTab === "about" ? "about" : "notes";
  const subtitle =
    String(notes.length) +
    " / " +
    String(maxNotes) +
    " notes stored" +
    (state.lastServer ? " - " + state.lastServer : "");

  const tabBody =
    activeTab === "about" ? buildAboutTab(state) : buildNotesTab(state);

  return {
    title: "Example Plugin",
    header: {
      title: "Example Plugin",
      subtitle: subtitle,
      badge: state.connected ? "Connected" : "Offline",
      actions: [
        {
          id: "clear_notes",
          label: "Clear",
          icon: "close",
          style: "danger",
        },
      ],
    },
    tabs: {
      active: activeTab,
      items: [
        { id: "notes", label: "Notes" },
        { id: "about", label: "About" },
      ],
    },
    controls: tabBody.controls,
    items: tabBody.items,
    empty_text: tabBody.empty_text,
  };
}

module.exports = {
  buildPanelSpec: buildPanelSpec,
};
