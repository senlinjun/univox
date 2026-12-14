import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:univox/l10n/generated/app_localizations.dart';
import 'package:univox/plugins/plugin_manager.dart';
import 'package:univox/plugins/ui/plugin_panel_controller.dart';
import 'package:univox/plugins/ui/plugin_panel_screen.dart';
import 'package:univox/services/rtmp_service.dart';

import 'plugin_manager_test.dart';

void main() {
  testWidgets(
    'PluginPanelScreen renders declarative controls, QR modal, items, and dispatches ui_event',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final fakeBridge = FakePluginNativeBridge();
      final rtmp = RtmpService.forTest();

      final container = ProviderContainer(
        overrides: [pluginNativeBridgeProvider.overrideWithValue(fakeBridge)],
      );
      addTearDown(container.dispose);

      container.read(pluginPanelProvider.notifier).handleUiEvent({
        'type': 'ui_open_panel',
        'plugin_id': 'demo.plug',
        'spec': {
          'title': 'Demo Plugin',
          'header': {
            'title': 'Guest',
            'subtitle': 'Not signed in',
            'actions': [
              {'id': 'login', 'label': 'Sign In', 'style': 'filled'},
            ],
          },
          'tabs': {
            'active': 'search',
            'items': [
              {'id': 'search', 'label': 'Search'},
              {'id': 'fav', 'label': 'Favorites'},
            ],
          },
          'controls': [
            {
              'type': 'search_bar',
              'id': 'q',
              'placeholder': 'Search...',
              'submit_label': 'Go',
            },
          ],
          'items': [
            {
              'id': 'vid:1',
              'title': 'First Video',
              'subtitle': 'Author',
              'meta': '03:20',
            },
          ],
          'now_playing': {
            'title': 'Playing P1',
            'subtitle': '1080P',
            'badge': 'P1/3',
            'actions': [
              {'id': 'next', 'icon': 'skip_next', 'tooltip': 'Next'},
            ],
          },
        },
      }, pluginName: 'Demo Plugin');

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: PluginPanelScreen(rtmpService: rtmp),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Demo Plugin'), findsOneWidget);
      expect(find.text('Sign In'), findsOneWidget);
      expect(find.text('First Video'), findsOneWidget);
      expect(find.text('Playing P1'), findsOneWidget);

      await tester.tap(find.text('First Video'));
      await tester.pump();
      expect(
        fakeBridge.invocations.any(
          (i) =>
              i.id == 'demo.plug' &&
              i.hook == 'ui_event' &&
              i.payload['event_type'] == 'item_tap' &&
              i.payload['id'] == 'vid:1',
        ),
        isTrue,
      );

      await tester.tap(find.text('Favorites'));
      await tester.pump();
      expect(
        fakeBridge.invocations.any(
          (i) =>
              i.id == 'demo.plug' &&
              i.hook == 'ui_event' &&
              i.payload['event_type'] == 'tab_change' &&
              i.payload['id'] == 'fav',
        ),
        isTrue,
      );

      // Update panel with a QR login modal and verify it renders.
      container.read(pluginPanelProvider.notifier).handleUiEvent({
        'type': 'ui_update_panel',
        'plugin_id': 'demo.plug',
        'spec': {
          'title': 'Demo Plugin',
          'modal': {
            'title': 'QR Login',
            'close_id': 'close_login',
            'controls': [
              {
                'type': 'qr_code',
                'data': 'https://example.com/qr',
                'status': 'Waiting for scan',
              },
            ],
          },
        },
      }, pluginName: 'Demo Plugin');
      await tester.pump();

      expect(find.text('QR Login'), findsOneWidget);
      expect(find.text('Waiting for scan'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );
}
