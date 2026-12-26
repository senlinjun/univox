import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:univox/models/user_settings.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('UserSettingsNotifier', () {
    test('loads empty defaults cleanly', () async {
      SharedPreferences.setMockInitialValues({});
      final container = ProviderContainer();
      addTearDown(container.dispose);

      await container.read(userSettingsProvider.notifier).ensureLoaded();
      final state = container.read(userSettingsProvider);

      expect(state.loaded, isTrue);
      expect(state.hasPrompted, isFalse);
      expect(state.defaultNickname, '');
      expect(
        state.effectiveDefaultNickname,
        UserSettingsState.fallbackNickname,
      );
    });

    test(
      'setDefaultNickname trims, persists, and reloads across containers',
      () async {
        SharedPreferences.setMockInitialValues({});
        final first = ProviderContainer();
        addTearDown(first.dispose);

        await first
            .read(userSettingsProvider.notifier)
            .setDefaultNickname('  Alice  ');
        final state = first.read(userSettingsProvider);

        expect(state.defaultNickname, 'Alice');
        expect(state.effectiveDefaultNickname, 'Alice');
        expect(state.hasPrompted, isTrue);
        expect(state.loaded, isTrue);

        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('default_nickname'), 'Alice');
        expect(prefs.getBool('default_nickname_prompted'), isTrue);

        final second = ProviderContainer();
        addTearDown(second.dispose);
        await second.read(userSettingsProvider.notifier).ensureLoaded();
        final reloaded = second.read(userSettingsProvider);

        expect(reloaded.defaultNickname, 'Alice');
        expect(reloaded.hasPrompted, isTrue);
        expect(reloaded.loaded, isTrue);
      },
    );

    test('markPrompted sets hasPrompted and persists', () async {
      SharedPreferences.setMockInitialValues({});
      final container = ProviderContainer();
      addTearDown(container.dispose);

      await container.read(userSettingsProvider.notifier).markPrompted();
      final state = container.read(userSettingsProvider);

      expect(state.hasPrompted, isTrue);
      expect(state.loaded, isTrue);
      expect(state.defaultNickname, '');

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('default_nickname_prompted'), isTrue);
    });
  });
}
