import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:univox/l10n/generated/app_localizations.dart';
import 'package:univox/models/server.dart';
import 'package:univox/theme/graphite_query_tokens.dart';
import 'package:univox/theme/graphite_query_widgets.dart';
import 'package:univox/widgets/default_nickname_dialog.dart';
import 'package:univox/widgets/server_form_dialog.dart';

Widget _harness(Widget child) => MaterialApp(
  locale: const Locale('en'),
  supportedLocales: AppLocalizations.supportedLocales,
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  theme: GraphiteQueryTheme.dark(),
  home: Scaffold(body: child),
);

void main() {
  group('showDefaultNicknameDialog', () {
    testWidgets('Save is disabled for empty/whitespace and returns trimmed', (
      tester,
    ) async {
      String? result = 'sentinel';
      await tester.pumpWidget(
        _harness(
          Builder(
            builder: (context) => ElevatedButton(
              onPressed: () async {
                result = await showDefaultNicknameDialog(context);
              },
              child: const Text('Open'),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      final saveBtn = find.widgetWithText(GraphitePillButton, 'Save');
      expect(tester.widget<GraphitePillButton>(saveBtn).onPressed, isNull);

      await tester.enterText(find.byType(TextField), '   ');
      await tester.pump();
      expect(tester.widget<GraphitePillButton>(saveBtn).onPressed, isNull);

      await tester.enterText(find.byType(TextField), '  Bob  ');
      await tester.pump();
      expect(tester.widget<GraphitePillButton>(saveBtn).onPressed, isNotNull);

      await tester.tap(saveBtn);
      await tester.pumpAndSettle();
      expect(result, 'Bob');
    });

    testWidgets('Skip returns null', (tester) async {
      String? result = 'sentinel';
      await tester.pumpWidget(
        _harness(
          Builder(
            builder: (context) => ElevatedButton(
              onPressed: () async {
                result = await showDefaultNicknameDialog(context);
              },
              child: const Text('Open'),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      await tester.tap(find.widgetWithText(GraphitePillButton, 'Skip'));
      await tester.pumpAndSettle();
      expect(result, isNull);
    });
  });

  group('ServerFormDialog default nickname handling', () {
    testWidgets('blank nickname stays empty and resolves to default', (
      tester,
    ) async {
      Server? saved;
      await tester.pumpWidget(
        _harness(
          Builder(
            builder: (context) => ElevatedButton(
              onPressed: () async {
                saved = await showDialog<Server>(
                  context: context,
                  builder: (_) =>
                      const ServerFormDialog(defaultNickname: 'Alice'),
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      expect(find.text('Nickname (default: Alice)'), findsOneWidget);

      await tester.enterText(
        find.widgetWithText(TextField, 'Address (e.g. ts.example.com)'),
        'ts.example.com',
      );
      await tester.tap(find.widgetWithText(GraphitePillButton, 'Save'));
      await tester.pumpAndSettle();

      expect(saved, isNotNull);
      expect(saved!.nickname, '');
      expect(saved!.effectiveNickname('Alice'), 'Alice');
    });

    testWidgets('explicit server nickname overrides default', (tester) async {
      Server? saved;
      await tester.pumpWidget(
        _harness(
          Builder(
            builder: (context) => ElevatedButton(
              onPressed: () async {
                saved = await showDialog<Server>(
                  context: context,
                  builder: (_) =>
                      const ServerFormDialog(defaultNickname: 'Alice'),
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.widgetWithText(TextField, 'Address (e.g. ts.example.com)'),
        'ts.example.com',
      );
      await tester.enterText(
        find.widgetWithText(TextField, 'Nickname (default: Alice)'),
        'Custom',
      );
      await tester.tap(find.widgetWithText(GraphitePillButton, 'Save'));
      await tester.pumpAndSettle();

      expect(saved, isNotNull);
      expect(saved!.nickname, 'Custom');
      expect(saved!.effectiveNickname('Alice'), 'Custom');
    });
  });
}
