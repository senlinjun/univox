import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'plugin_manifest.dart';

enum PluginImportError {
  invalidZip,
  tooLarge,
  unsafePath,
  missingManifest,
  invalidManifest,
  missingEntryScript,
}

class PluginImportException implements Exception {
  final PluginImportError error;
  final String detail;

  const PluginImportException(this.error, [this.detail = '']);

  @override
  String toString() => 'PluginImportException($error: $detail)';
}

class InspectedPluginPackage {
  final PluginManifest manifest;
  final Map<String, Uint8List> files;

  const InspectedPluginPackage({required this.manifest, required this.files});
}

class InstalledPluginPackage {
  final PluginManifest manifest;
  final String dirPath;
  final bool bundled;

  const InstalledPluginPackage({
    required this.manifest,
    required this.dirPath,
    required this.bundled,
  });
}

class _BundledPluginSpec {
  final String id;
  final String assetDir;
  final List<String> files;
  final bool defaultEnabled;

  const _BundledPluginSpec({
    required this.id,
    required this.assetDir,
    required this.files,
    required this.defaultEnabled,
  });
}

class PluginPackageStore {
  static const int maxZipBytes = 25 * 1024 * 1024;
  static const int maxArchiveEntries = 128;
  static const int maxScriptBytes = 1024 * 1024;

  static const _pluginsDirName = 'plugins';
  static const installedIdsKey = 'plugins_installed_ids';
  static const seededIdsKey = 'plugins_seeded_ids';
  static const enabledIdsKey = 'plugins_enabled_ids';
  static const configPrefix = 'plugin_cfg_';

  static const _bundledSpecs = <_BundledPluginSpec>[
    _BundledPluginSpec(
      id: 'univox.entry_sound',
      assetDir: 'assets/plugins/entry_sound',
      files: ['manifest.json', 'main.js'],
      defaultEnabled: true,
    ),
  ];

  final Directory? _rootDirOverride;
  final Directory? _docsDirOverride;
  final Future<String> Function(String assetKey)? _assetLoader;

  PluginPackageStore({
    Directory? rootDirOverride,
    Directory? docsDirOverride,
    Future<String> Function(String assetKey)? assetLoader,
  }) : _rootDirOverride = rootDirOverride,
       _docsDirOverride = docsDirOverride,
       _assetLoader = assetLoader;

  Future<Directory> _docsDir() async =>
      _docsDirOverride ?? await getApplicationDocumentsDirectory();

  Future<Directory> pluginsRoot() async {
    if (_rootDirOverride != null) {
      if (!await _rootDirOverride.exists()) {
        await _rootDirOverride.create(recursive: true);
      }
      return _rootDirOverride;
    }
    final docs = await _docsDir();
    final dir = Directory('${docs.path}/$_pluginsDirName');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<Directory> pluginDir(String id) async {
    final root = await pluginsRoot();
    return Directory('${root.path}/$id');
  }

  Future<String> _loadAssetString(String key) =>
      _assetLoader != null ? _assetLoader(key) : rootBundle.loadString(key);

  /// Validates a raw `.zip` / `.univoxplugin` archive without mutating disk.
  InspectedPluginPackage inspectZipBytes(Uint8List bytes) {
    if (bytes.isEmpty) {
      throw const PluginImportException(PluginImportError.invalidZip, 'empty');
    }
    if (bytes.length > maxZipBytes) {
      throw const PluginImportException(
        PluginImportError.tooLarge,
        'archive exceeds 25 MB',
      );
    }

    Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(bytes);
    } catch (e) {
      throw PluginImportException(PluginImportError.invalidZip, '$e');
    }

    final fileEntries = archive.where((e) => e.isFile).toList();
    if (fileEntries.length > maxArchiveEntries) {
      throw const PluginImportException(
        PluginImportError.tooLarge,
        'too many archive entries',
      );
    }

    final rawFiles = <String, Uint8List>{};
    for (final entry in fileEntries) {
      final norm = _sanitizeArchivePath(entry.name);
      final data = Uint8List.fromList(entry.content as List<int>);
      if (norm.toLowerCase().endsWith('.js') && data.length > maxScriptBytes) {
        throw PluginImportException(
          PluginImportError.tooLarge,
          '$norm exceeds 1 MB script limit',
        );
      }
      rawFiles[norm] = data;
    }

    // Unwrap an optional single top-level wrapper folder (e.g. MyPlugin/manifest.json).
    var files = rawFiles;
    if (!files.containsKey('manifest.json') && files.isNotEmpty) {
      final topDirs = files.keys
          .map((k) => k.contains('/') ? k.split('/').first : '')
          .toSet();
      if (topDirs.length == 1 && topDirs.first.isNotEmpty) {
        final prefix = '${topDirs.first}/';
        if (files.containsKey('${prefix}manifest.json')) {
          files = {
            for (final e in files.entries)
              if (e.key.startsWith(prefix))
                e.key.substring(prefix.length): e.value,
          };
        }
      }
    }

    final manifestBytes = files['manifest.json'];
    if (manifestBytes == null) {
      throw const PluginImportException(
        PluginImportError.missingManifest,
        'manifest.json missing',
      );
    }

    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(manifestBytes));
    } catch (e) {
      throw PluginImportException(PluginImportError.invalidManifest, '$e');
    }
    if (decoded is! Map<String, dynamic>) {
      throw const PluginImportException(
        PluginImportError.invalidManifest,
        'manifest.json must be a JSON object',
      );
    }

    final PluginManifest manifest;
    try {
      manifest = PluginManifest.fromJson(decoded);
    } on PluginManifestException catch (e) {
      throw PluginImportException(PluginImportError.invalidManifest, e.message);
    }

    if (!files.containsKey(manifest.entry)) {
      throw PluginImportException(
        PluginImportError.missingEntryScript,
        'entry script "${manifest.entry}" not found in archive',
      );
    }

    return InspectedPluginPackage(manifest: manifest, files: files);
  }

  /// Extracts a validated plugin archive into `<docs>/plugins/<id>/`.
  /// Preserves any user-configured `data/` files on upgrade.
  Future<InstalledPluginPackage> installInspected(
    InspectedPluginPackage pkg,
  ) async {
    final dir = await pluginDir(pkg.manifest.id);
    if (await dir.exists()) {
      // Remove old code/assets while preserving `data/` user files.
      await for (final entity in dir.list()) {
        final base = _basename(entity.path);
        if (base == 'data') continue;
        await entity.delete(recursive: true);
      }
    } else {
      await dir.create(recursive: true);
    }

    for (final entry in pkg.files.entries) {
      if (entry.key == 'data' || entry.key.startsWith('data/')) continue;
      final out = File('${dir.path}/${entry.key}');
      await out.parent.create(recursive: true);
      await out.writeAsBytes(entry.value, flush: true);
    }

    final prefs = await SharedPreferences.getInstance();
    final ids = [...(prefs.getStringList(installedIdsKey) ?? const <String>[])];
    if (!ids.contains(pkg.manifest.id)) {
      ids.add(pkg.manifest.id);
      await prefs.setStringList(installedIdsKey, ids);
    }

    final isBundled = _bundledSpecs.any((s) => s.id == pkg.manifest.id);
    return InstalledPluginPackage(
      manifest: pkg.manifest,
      dirPath: dir.path,
      bundled: isBundled,
    );
  }

  Future<InstalledPluginPackage> installZipBytes(Uint8List bytes) async {
    final inspected = inspectZipBytes(bytes);
    return installInspected(inspected);
  }

  Future<void> uninstall(String id) async {
    final prefs = await SharedPreferences.getInstance();
    final installed = (prefs.getStringList(installedIdsKey) ?? const <String>[])
        .where((e) => e != id)
        .toList();
    await prefs.setStringList(installedIdsKey, installed);

    final enabled = (prefs.getStringList(enabledIdsKey) ?? const <String>[])
        .where((e) => e != id)
        .toList();
    await prefs.setStringList(enabledIdsKey, enabled);
    await prefs.remove('$configPrefix$id');

    final dir = await pluginDir(id);
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
  }

  /// Seeds official bundled dynamic plugins on first launch (or when [force]
  /// is true via "Restore bundled plugins"), and runs one-time migration for
  /// legacy Entry Sound settings + `<docs>/entry_sounds/default.wav`.
  Future<void> seedBundledPlugins({bool force = false}) async {
    final prefs = await SharedPreferences.getInstance();
    final seeded = [...(prefs.getStringList(seededIdsKey) ?? const <String>[])];
    final installed = [
      ...(prefs.getStringList(installedIdsKey) ?? const <String>[]),
    ];
    final enabled = [
      ...(prefs.getStringList(enabledIdsKey) ?? const <String>[]),
    ];

    for (final spec in _bundledSpecs) {
      final alreadySeeded = seeded.contains(spec.id);
      final dir = await pluginDir(spec.id);
      if (!force && alreadySeeded && !installed.contains(spec.id)) {
        // User explicitly uninstalled a bundled plugin; do not resurrect it.
        continue;
      }

      final manifestFile = File('${dir.path}/manifest.json');
      final missingOnDisk = !await manifestFile.exists();
      final needsLegacyUpgrade =
          !missingOnDisk && await _needsLegacyScriptUpgrade(manifestFile, dir);
      if (!force && alreadySeeded && !missingOnDisk && !needsLegacyUpgrade) {
        continue;
      }

      if (await dir.exists()) {
        // Remove stale script/manifest files (e.g., legacy main.lua) while
        // preserving user-configured `data/` files.
        await for (final entity in dir.list()) {
          if (_basename(entity.path) == 'data') continue;
          await entity.delete(recursive: true);
        }
      } else {
        await dir.create(recursive: true);
      }

      for (final rel in spec.files) {
        final content = await _loadAssetString('${spec.assetDir}/$rel');
        final out = File('${dir.path}/$rel');
        await out.parent.create(recursive: true);
        await out.writeAsString(content, flush: true);
      }

      if (!installed.contains(spec.id)) {
        installed.add(spec.id);
      }
      if (!seeded.contains(spec.id)) {
        seeded.add(spec.id);
        if (spec.id == 'univox.entry_sound') {
          await _migrateLegacyEntrySound(prefs, dir, enabled);
        } else if (spec.defaultEnabled && !enabled.contains(spec.id)) {
          enabled.add(spec.id);
        }
      } else if (force && spec.defaultEnabled && !enabled.contains(spec.id)) {
        enabled.add(spec.id);
      }
    }

    await prefs.setStringList(seededIdsKey, seeded);
    await prefs.setStringList(installedIdsKey, installed);
    await prefs.setStringList(enabledIdsKey, enabled);
  }

  static Future<bool> _needsLegacyScriptUpgrade(
    File manifestFile,
    Directory dir,
  ) async {
    try {
      final decoded = jsonDecode(await manifestFile.readAsString());
      if (decoded is! Map<String, dynamic>) return true;
      final entry = decoded['entry'];
      if (entry is! String || !entry.trim().toLowerCase().endsWith('.js')) {
        return true;
      }
      final entryFile = File('${dir.path}/${entry.trim()}');
      return !await entryFile.exists();
    } catch (_) {
      return true;
    }
  }

  Future<void> _migrateLegacyEntrySound(
    SharedPreferences prefs,
    Directory pluginDir,
    List<String> enabledList,
  ) async {
    const id = 'univox.entry_sound';
    final legacyEnabled = prefs.getBool('entry_sound_enabled');
    final legacyEcho = prefs.getBool('entry_sound_local_echo');
    final legacyName = prefs.getString('entry_sound_name');

    final docs = await _docsDir();
    final legacyFile = File('${docs.path}/entry_sounds/default.wav');
    final cfg = loadConfigSync(prefs, id);

    if (await legacyFile.exists()) {
      final dataDir = Directory('${pluginDir.path}/data');
      await dataDir.create(recursive: true);
      final dest = File('${dataDir.path}/sound_file.wav');
      await dest.writeAsBytes(await legacyFile.readAsBytes(), flush: true);
      cfg['sound_file'] = 'data/sound_file.wav';
      cfg['sound_file_name'] = (legacyName != null && legacyName.isNotEmpty)
          ? legacyName
          : 'default.wav';
    }
    if (legacyEcho != null) {
      cfg['local_echo'] = legacyEcho;
    }
    if (cfg.isNotEmpty) {
      await prefs.setString('$configPrefix$id', jsonEncode(cfg));
    }

    final shouldEnable = legacyEnabled ?? true;
    if (shouldEnable && !enabledList.contains(id)) {
      enabledList.add(id);
    }
  }

  Future<List<InstalledPluginPackage>> listInstalled() async {
    final prefs = await SharedPreferences.getInstance();
    final ids = prefs.getStringList(installedIdsKey) ?? const <String>[];
    final validIds = <String>[];
    final out = <InstalledPluginPackage>[];

    for (final id in ids) {
      final dir = await pluginDir(id);
      final mf = File('${dir.path}/manifest.json');
      if (!await mf.exists()) continue;
      try {
        final decoded = jsonDecode(await mf.readAsString());
        if (decoded is! Map<String, dynamic>) continue;
        final manifest = PluginManifest.fromJson(decoded);
        if (manifest.id != id) continue;
        if (!await File('${dir.path}/${manifest.entry}').exists()) continue;
        validIds.add(id);
        out.add(
          InstalledPluginPackage(
            manifest: manifest,
            dirPath: dir.path,
            bundled: _bundledSpecs.any((s) => s.id == id),
          ),
        );
      } catch (_) {
        // Skip corrupt plugin packages on disk.
      }
    }

    if (validIds.length != ids.length) {
      await prefs.setStringList(installedIdsKey, validIds);
    }
    return out;
  }

  Future<String> storeSettingFile({
    required String pluginId,
    required String settingKey,
    required Uint8List bytes,
    required String fileName,
  }) async {
    final dir = await pluginDir(pluginId);
    final dataDir = Directory('${dir.path}/data');
    await dataDir.create(recursive: true);

    final ext = _safeExt(fileName);
    final rel = 'data/$settingKey$ext';
    final target = File('${dir.path}/$rel');
    await target.writeAsBytes(bytes, flush: true);
    return rel;
  }

  Future<void> clearSettingFile({
    required String pluginId,
    required String relPath,
  }) async {
    if (!relPath.startsWith('data/') || relPath.contains('..')) return;
    final dir = await pluginDir(pluginId);
    final target = File('${dir.path}/$relPath');
    if (await target.exists()) {
      await target.delete();
    }
  }

  static Map<String, dynamic> loadConfigSync(
    SharedPreferences prefs,
    String id,
  ) {
    final raw = prefs.getString('$configPrefix$id');
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return Map.of(decoded);
    } catch (_) {}
    return {};
  }

  static String _sanitizeArchivePath(String raw) {
    final norm = raw.replaceAll('\\', '/');
    if (norm.isEmpty ||
        norm.startsWith('/') ||
        norm.contains(':') ||
        norm.split('/').any((seg) => seg == '..' || seg.isEmpty)) {
      throw PluginImportException(
        PluginImportError.unsafePath,
        'unsafe archive entry: $raw',
      );
    }
    return norm;
  }

  static String _basename(String path) {
    final norm = path.replaceAll('\\', '/');
    final idx = norm.lastIndexOf('/');
    return idx >= 0 ? norm.substring(idx + 1) : norm;
  }

  static String _safeExt(String fileName) {
    final base = _basename(fileName);
    final dot = base.lastIndexOf('.');
    if (dot <= 0) return '';
    final ext = base.substring(dot).toLowerCase();
    return RegExp(r'^\.[a-z0-9]{1,10}$').hasMatch(ext) ? ext : '';
  }
}
