/// Permissions that a Univox dynamic plugin package can request in `manifest.json`.
enum PluginPermission {
  eventsRead('events.read', isElevated: false),
  chatSend('chat.send', isElevated: false),
  commands('commands', isElevated: false),
  moderation('moderation', isElevated: true),
  notifications('notifications', isElevated: false),
  audioSfx('audio.sfx', isElevated: false),
  audioInject('audio.inject', isElevated: false),
  audioDsp('audio.dsp', isElevated: true),
  storage('storage', isElevated: false),
  network('network', isElevated: true),
  rtmpPublish('rtmp.publish', isElevated: false);

  final String wireName;
  final bool isElevated;

  const PluginPermission(this.wireName, {required this.isElevated});

  static PluginPermission? fromWire(String value) {
    for (final p in values) {
      if (p.wireName == value) return p;
    }
    return null;
  }
}

enum PluginSettingType {
  boolToggle('bool'),
  slider('slider'),
  text('text'),
  select('select'),
  file('file');

  final String wireName;

  const PluginSettingType(this.wireName);

  static PluginSettingType? fromWire(String? value) {
    for (final t in values) {
      if (t.wireName == value) return t;
    }
    return null;
  }
}

class PluginSelectOption {
  final String value;
  final String label;

  const PluginSelectOption({required this.value, required this.label});

  factory PluginSelectOption.fromJson(Map<String, dynamic> json) {
    final val = json['value'];
    final label = json['label'];
    if (val is! String || val.isEmpty || label is! String || label.isEmpty) {
      throw const PluginManifestException('Invalid select option');
    }
    return PluginSelectOption(value: val, label: label);
  }
}

class PluginSettingField {
  final String key;
  final PluginSettingType type;
  final String label;
  final String description;
  final dynamic defaultValue;
  final double min;
  final double max;
  final double step;
  final List<PluginSelectOption> options;
  final List<String> extensions;
  final bool previewAudio;

  const PluginSettingField({
    required this.key,
    required this.type,
    required this.label,
    this.description = '',
    this.defaultValue,
    this.min = 0.0,
    this.max = 100.0,
    this.step = 1.0,
    this.options = const [],
    this.extensions = const [],
    this.previewAudio = false,
  });

  factory PluginSettingField.fromJson(Map<String, dynamic> json) {
    final key = json['key'];
    final type = PluginSettingType.fromWire(json['type'] as String?);
    final label = json['label'];
    if (key is! String ||
        !RegExp(r'^[a-zA-Z0-9_]{1,48}$').hasMatch(key) ||
        type == null ||
        label is! String ||
        label.trim().isEmpty) {
      throw PluginManifestException('Invalid setting field: $json');
    }

    final description = json['description'] as String? ?? '';
    final min = (json['min'] as num?)?.toDouble() ?? 0.0;
    final max = (json['max'] as num?)?.toDouble() ?? 100.0;
    final step = (json['step'] as num?)?.toDouble() ?? 1.0;

    final rawOpts = json['options'];
    final options = <PluginSelectOption>[];
    if (rawOpts is List) {
      for (final o in rawOpts) {
        if (o is Map<String, dynamic>) {
          options.add(PluginSelectOption.fromJson(o));
        }
      }
    }
    if (type == PluginSettingType.select && options.isEmpty) {
      throw PluginManifestException('Select setting "$key" has no options');
    }

    final rawExts = json['extensions'];
    final extensions = <String>[
      if (rawExts is List)
        for (final e in rawExts)
          if (e is String && e.trim().isNotEmpty)
            e.trim().toLowerCase().replaceAll('.', ''),
    ];

    dynamic defVal = json['default'];
    switch (type) {
      case PluginSettingType.boolToggle:
        defVal = defVal is bool ? defVal : false;
      case PluginSettingType.slider:
        final d = (defVal is num) ? defVal.toDouble() : min;
        defVal = d.clamp(min, max > min ? max : min);
      case PluginSettingType.text:
        defVal = defVal is String ? defVal : '';
      case PluginSettingType.select:
        final valid = options.any((o) => o.value == defVal);
        defVal = valid ? defVal as String : options.first.value;
      case PluginSettingType.file:
        defVal = defVal is String ? defVal : '';
    }

    return PluginSettingField(
      key: key,
      type: type,
      label: label.trim(),
      description: description,
      defaultValue: defVal,
      min: min,
      max: max > min ? max : min + 1.0,
      step: step > 0 ? step : 1.0,
      options: options,
      extensions: extensions,
      previewAudio: json['preview_audio'] == true,
    );
  }
}

class PluginCommandContribution {
  final String name;
  final String usage;
  final String description;
  final List<String> protocols;
  final String? requiresCapability;

  const PluginCommandContribution({
    required this.name,
    required this.usage,
    required this.description,
    this.protocols = const ['*'],
    this.requiresCapability,
  });

  factory PluginCommandContribution.fromJson(Map<String, dynamic> json) {
    final name = json['name'];
    if (name is! String || !RegExp(r'^[a-z0-9_-]{1,32}$').hasMatch(name)) {
      throw PluginManifestException('Invalid command name: $name');
    }
    return PluginCommandContribution(
      name: name,
      usage: json['usage'] as String? ?? '/$name',
      description: json['description'] as String? ?? '',
      protocols: _parseProtocols(json['protocols']),
      requiresCapability: json['requires_capability'] as String?,
    );
  }
}

class PluginUiActionContribution {
  final String id;
  final String label;
  final String icon;
  final List<String> protocols;
  final String? requiresCapability;

  const PluginUiActionContribution({
    required this.id,
    required this.label,
    required this.icon,
    this.protocols = const ['*'],
    this.requiresCapability,
  });

  factory PluginUiActionContribution.fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final label = json['label'];
    if (id is! String ||
        !RegExp(r'^[a-zA-Z0-9._-]{1,48}$').hasMatch(id) ||
        label is! String ||
        label.trim().isEmpty) {
      throw PluginManifestException('Invalid UI action: $json');
    }
    return PluginUiActionContribution(
      id: id,
      label: label.trim(),
      icon: json['icon'] as String? ?? 'extension',
      protocols: _parseProtocols(json['protocols']),
      requiresCapability: json['requires_capability'] as String?,
    );
  }
}

class PluginManifestException implements Exception {
  final String message;
  const PluginManifestException(this.message);

  @override
  String toString() => 'PluginManifestException: $message';
}

/// Returns capabilities exposed by a protocol backend (`ts3`, `voxcore`).
Set<String> protocolCapabilities(String protocol) => switch (protocol) {
  'ts3' => const {
    'voice',
    'chat',
    'poke',
    'file_transfer',
    'permissions',
    'privilege_key',
  },
  'voxcore' => const {
    'voice',
    'chat',
    'poke',
    'file_transfer',
    'permissions',
    'rtmp_stream',
  },
  _ => const {},
};

List<String> _parseProtocols(Object? raw) {
  if (raw == null) return const ['*'];
  if (raw is! List || raw.isEmpty) {
    throw const PluginManifestException('protocols must be a non-empty list');
  }
  final out = <String>[];
  for (final item in raw) {
    if (item is! String || item.trim().isEmpty) {
      throw const PluginManifestException('Invalid protocol entry');
    }
    out.add(item.trim().toLowerCase());
  }
  return out;
}

class PluginManifest {
  static final _idPattern = RegExp(r'^[a-z0-9][a-z0-9._-]{1,63}$');

  final int schemaVersion;
  final String id;
  final String name;
  final String version;
  final String author;
  final String description;
  final String entry;
  final String? minAppVersion;
  final List<String> protocols;
  final List<PluginPermission> permissions;
  final List<String> allowedHosts;
  final String? panelAction;
  final List<PluginSettingField> settings;
  final List<PluginCommandContribution> commands;
  final List<PluginUiActionContribution> toolbarActions;
  final List<PluginUiActionContribution> channelMenuActions;
  final List<PluginUiActionContribution> clientMenuActions;

  const PluginManifest({
    required this.schemaVersion,
    required this.id,
    required this.name,
    required this.version,
    required this.author,
    required this.description,
    required this.entry,
    this.minAppVersion,
    this.protocols = const ['*'],
    this.permissions = const [],
    this.allowedHosts = const [],
    this.panelAction,
    this.settings = const [],
    this.commands = const [],
    this.toolbarActions = const [],
    this.channelMenuActions = const [],
    this.clientMenuActions = const [],
  });

  bool supportsProtocol(String activeProtocol) {
    if (protocols.contains('*')) return true;
    if (activeProtocol.isEmpty) return false;
    return protocols.contains(activeProtocol);
  }

  bool contributionMatches(
    List<String> itemProtocols,
    String? requiresCapability,
    String activeProtocol,
  ) {
    if (!supportsProtocol(activeProtocol)) return false;
    if (!itemProtocols.contains('*')) {
      if (activeProtocol.isEmpty || !itemProtocols.contains(activeProtocol)) {
        return false;
      }
    }
    if (requiresCapability != null && requiresCapability.isNotEmpty) {
      if (activeProtocol.isEmpty) return false;
      if (!protocolCapabilities(activeProtocol).contains(requiresCapability)) {
        return false;
      }
    }
    return true;
  }

  Map<String, dynamic> defaultConfig() {
    final map = <String, dynamic>{};
    for (final s in settings) {
      map[s.key] = s.defaultValue;
    }
    return map;
  }

  factory PluginManifest.fromJson(Map<String, dynamic> json) {
    final schemaVersion = (json['schema_version'] as num?)?.toInt();
    if (schemaVersion != 1) {
      throw PluginManifestException(
        'Unsupported manifest schema_version: $schemaVersion',
      );
    }

    final id = json['id'];
    if (id is! String || !_idPattern.hasMatch(id)) {
      throw PluginManifestException('Invalid plugin id: $id');
    }

    final name = json['name'];
    if (name is! String || name.trim().isEmpty) {
      throw const PluginManifestException('Missing plugin name');
    }

    final version = json['version'];
    if (version is! String || version.trim().isEmpty) {
      throw const PluginManifestException('Missing plugin version');
    }

    final author = json['author'] as String? ?? 'Unknown';
    final description = json['description'] as String? ?? '';

    final entry = json['entry'];
    if (entry is! String ||
        entry.trim().isEmpty ||
        entry.contains('..') ||
        entry.startsWith('/') ||
        entry.startsWith('\\') ||
        !entry.trim().toLowerCase().endsWith('.js')) {
      throw PluginManifestException('Invalid entry script path: $entry');
    }

    final protocols = _parseProtocols(json['protocols']);

    final permissions = <PluginPermission>[];
    final rawPerms = json['permissions'];
    if (rawPerms is List) {
      for (final p in rawPerms) {
        if (p is! String) {
          throw PluginManifestException('Invalid permission: $p');
        }
        final parsed = PluginPermission.fromWire(p);
        if (parsed == null) {
          throw PluginManifestException('Unknown permission: $p');
        }
        if (!permissions.contains(parsed)) {
          permissions.add(parsed);
        }
      }
    } else if (rawPerms != null) {
      throw const PluginManifestException('permissions must be a list');
    }

    final allowedHosts = <String>[];
    final rawHosts = json['allowed_hosts'];
    if (rawHosts is List) {
      for (final h in rawHosts) {
        if (h is! String) {
          throw PluginManifestException('Invalid allowed_hosts entry: $h');
        }
        final trimmed = h.trim().toLowerCase();
        if (trimmed.isEmpty ||
            trimmed.contains('/') ||
            trimmed.contains(':') ||
            trimmed.contains(' ')) {
          throw PluginManifestException('Invalid allowed_hosts entry: $h');
        }
        if (!allowedHosts.contains(trimmed)) {
          allowedHosts.add(trimmed);
        }
      }
    } else if (rawHosts != null) {
      throw const PluginManifestException('allowed_hosts must be a list');
    }

    final rawPanelAction = json['panel_action'];
    String? panelAction;
    if (rawPanelAction != null) {
      if (rawPanelAction is! String ||
          !RegExp(r'^[a-zA-Z0-9._-]{1,48}$').hasMatch(rawPanelAction)) {
        throw PluginManifestException('Invalid panel_action: $rawPanelAction');
      }
      panelAction = rawPanelAction;
    }

    final settings = <PluginSettingField>[];
    final rawSettings = json['settings'];
    if (rawSettings is List) {
      for (final item in rawSettings) {
        if (item is Map<String, dynamic>) {
          settings.add(PluginSettingField.fromJson(item));
        }
      }
    }

    final commands = <PluginCommandContribution>[];
    final rawCommands = json['commands'];
    if (rawCommands is List) {
      for (final item in rawCommands) {
        if (item is Map<String, dynamic>) {
          commands.add(PluginCommandContribution.fromJson(item));
        }
      }
    }

    List<PluginUiActionContribution> parseActions(Object? raw) {
      final out = <PluginUiActionContribution>[];
      if (raw is List) {
        for (final item in raw) {
          if (item is Map<String, dynamic>) {
            out.add(PluginUiActionContribution.fromJson(item));
          }
        }
      }
      return out;
    }

    return PluginManifest(
      schemaVersion: schemaVersion!,
      id: id,
      name: name.trim(),
      version: version.trim(),
      author: author.trim(),
      description: description.trim(),
      entry: entry.trim().replaceAll('\\', '/'),
      minAppVersion: json['min_app_version'] as String?,
      protocols: protocols,
      permissions: permissions,
      allowedHosts: allowedHosts,
      panelAction: panelAction,
      settings: settings,
      commands: commands,
      toolbarActions: parseActions(json['toolbar_actions']),
      channelMenuActions: parseActions(json['channel_menu']),
      clientMenuActions: parseActions(json['client_menu']),
    );
  }
}
