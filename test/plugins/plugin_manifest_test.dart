import 'package:flutter_test/flutter_test.dart';
import 'package:univox/plugins/plugin_manifest.dart';

void main() {
  group('PluginManifest', () {
    test('parses valid manifest with settings, commands, and UI actions', () {
      final manifest = PluginManifest.fromJson({
        'schema_version': 1,
        'id': 'com.example.soundboard',
        'name': 'Soundboard',
        'version': '1.2.0',
        'author': 'Tester',
        'description': 'Plays clips',
        'entry': 'main.js',
        'protocols': ['ts3', 'voxcore'],
        'permissions': ['events.read', 'audio.inject', 'audio.dsp'],
        'settings': [
          {
            'key': 'gain',
            'type': 'slider',
            'label': 'Volume',
            'min': 0.0,
            'max': 2.0,
            'step': 0.1,
            'default': 1.5,
          },
          {
            'key': 'sound_file',
            'type': 'file',
            'label': 'Clip',
            'extensions': ['wav'],
            'preview_audio': true,
          },
        ],
        'commands': [
          {
            'name': 'boom',
            'usage': '/boom',
            'description': 'Play boom',
            'protocols': ['voxcore'],
            'requires_capability': 'rtmp_stream',
          },
        ],
        'toolbar_actions': [
          {'id': 'trigger', 'label': 'Trigger', 'icon': 'bolt'},
        ],
        'channel_menu': [
          {'id': 'ch_act', 'label': 'Channel Act', 'icon': 'campaign'},
        ],
        'client_menu': [
          {'id': 'cl_act', 'label': 'Client Act', 'icon': 'waving_hand'},
        ],
      });

      expect(manifest.id, 'com.example.soundboard');
      expect(manifest.permissions, contains(PluginPermission.audioDsp));
      expect(PluginPermission.audioDsp.isElevated, isTrue);
      expect(PluginPermission.moderation.isElevated, isTrue);
      expect(PluginPermission.eventsRead.isElevated, isFalse);

      expect(manifest.settings.length, 2);
      expect(manifest.settings[1].previewAudio, isTrue);
      expect(manifest.defaultConfig()['gain'], 1.5);

      expect(manifest.supportsProtocol('ts3'), isTrue);
      expect(manifest.supportsProtocol('voxcore'), isTrue);
      expect(manifest.supportsProtocol('unknown'), isFalse);

      final cmd = manifest.commands.single;
      expect(
        manifest.contributionMatches(
          cmd.protocols,
          cmd.requiresCapability,
          'voxcore',
        ),
        isTrue,
      );
      expect(
        manifest.contributionMatches(
          cmd.protocols,
          cmd.requiresCapability,
          'ts3',
        ),
        isFalse,
      );
    });

    test('parses network, rtmp.publish, allowed_hosts, and panel_action', () {
      final manifest = PluginManifest.fromJson({
        'schema_version': 1,
        'id': 'third.party.demo',
        'name': 'Demo',
        'version': '1.0.0',
        'entry': 'main.js',
        'protocols': ['voxcore'],
        'permissions': ['network', 'rtmp.publish'],
        'allowed_hosts': ['*.example.com', 'API.EXAMPLE.ORG'],
        'panel_action': 'open_panel',
      });

      expect(manifest.permissions, contains(PluginPermission.network));
      expect(manifest.permissions, contains(PluginPermission.rtmpPublish));
      expect(PluginPermission.network.isElevated, isTrue);
      expect(PluginPermission.rtmpPublish.isElevated, isFalse);
      expect(manifest.allowedHosts, ['*.example.com', 'api.example.org']);
      expect(manifest.panelAction, 'open_panel');

      expect(
        () => PluginManifest.fromJson({
          'schema_version': 1,
          'id': 'bad.hosts',
          'name': 'Bad',
          'version': '1.0.0',
          'entry': 'main.js',
          'allowed_hosts': ['https://example.com'],
        }),
        throwsA(isA<PluginManifestException>()),
      );
    });

    test('rejects invalid schema_version, id, entry path, and permission', () {
      expect(
        () => PluginManifest.fromJson({
          'schema_version': 1,
          'id': 'ok.id',
          'name': 'A',
          'version': '1.0',
          'entry': 'main.lua',
        }),
        throwsA(isA<PluginManifestException>()),
      );

      expect(
        () => PluginManifest.fromJson({
          'schema_version': 2,
          'id': 'ok.id',
          'name': 'A',
          'version': '1.0',
          'entry': 'main.js',
        }),
        throwsA(isA<PluginManifestException>()),
      );

      expect(
        () => PluginManifest.fromJson({
          'schema_version': 1,
          'id': '../bad',
          'name': 'A',
          'version': '1.0',
          'entry': 'main.js',
        }),
        throwsA(isA<PluginManifestException>()),
      );

      expect(
        () => PluginManifest.fromJson({
          'schema_version': 1,
          'id': 'ok.id',
          'name': 'A',
          'version': '1.0',
          'entry': '../escape.js',
        }),
        throwsA(isA<PluginManifestException>()),
      );

      expect(
        () => PluginManifest.fromJson({
          'schema_version': 1,
          'id': 'ok.id',
          'name': 'A',
          'version': '1.0',
          'entry': 'main.js',
          'permissions': ['root.all'],
        }),
        throwsA(isA<PluginManifestException>()),
      );
    });
  });
}
