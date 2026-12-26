import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:univox/theme/graphite_query_tokens.dart';
import 'package:univox/theme/graphite_query_widgets.dart';

void main() {
  test('GraphiteColors tokens match DESIGN.md exactly', () {
    expect(GraphiteColors.teal, const Color(0xFF22B8CF));
    expect(GraphiteColors.onTeal, const Color(0xFF0B2A30));
    expect(GraphiteColors.tealDim, const Color(0x3822B8CF));

    expect(GraphiteColors.canvas, const Color(0xFF141414));
    expect(GraphiteColors.grid, const Color(0xFF1E2122));
    expect(GraphiteColors.module, const Color(0xFF1F1F1F));
    expect(GraphiteColors.chip, const Color(0xFF2A2C2D));
    expect(GraphiteColors.hairline, const Color(0xFF2B2B2B));
    expect(GraphiteColors.outline, const Color(0xFF4A4A4A));

    expect(GraphiteColors.ink, const Color(0xFFF5F5F3));
    expect(GraphiteColors.text, const Color(0xFFD9D9D6));
    expect(GraphiteColors.secondary, const Color(0xFF9A9A97));
    expect(GraphiteColors.tertiary, const Color(0xFF6A6A68));

    expect(GraphiteColors.lightCanvas, const Color(0xFFF2F2F0));
    expect(GraphiteColors.lightGrid, const Color(0xFFE4E4E1));
    expect(GraphiteColors.lightModule, const Color(0xFFFFFFFF));
    expect(GraphiteColors.lightChip, const Color(0xFFECECEA));
    expect(GraphiteColors.lightHairline, const Color(0xFFDADAD7));
    expect(GraphiteColors.lightOutline, const Color(0xFFB9B9B6));
  });

  test('GraphiteRadii and GraphiteSpacing match DESIGN.md metrics', () {
    expect(GraphiteRadii.field, 6.0);
    expect(GraphiteRadii.chip, 8.0);
    expect(GraphiteRadii.module, 14.0);
    expect(GraphiteRadii.pill, 9999.0);

    expect(GraphiteSpacing.grid, 24.0);
    expect(GraphiteSpacing.margin, 20.0);
    expect(GraphiteSpacing.modulePadding, 18.0);
    expect(GraphiteSpacing.moduleGap, 12.0);
    expect(GraphiteSpacing.rowHeight, 48.0);
    expect(GraphiteSpacing.stepHeight, 34.0);
    expect(GraphiteSpacing.chipGap, 8.0);
    expect(GraphiteSpacing.sectionGap, 28.0);
    expect(GraphiteSpacing.navBarHeight, 52.0);
    expect(GraphiteSpacing.pillHeight, 54.0);
  });

  test(
    'GraphiteType forbids 600+ bold weights and keeps italic serif/tabular figures',
    () {
      final clampedBold = GraphiteType.body(fontWeight: FontWeight.w800);
      expect(clampedBold.fontWeight, FontWeight.w500);

      final clampedRow = GraphiteType.rowLabel(fontWeight: FontWeight.w700);
      expect(clampedRow.fontWeight, FontWeight.w500);

      final accent = GraphiteType.accentSerif();
      expect(accent.fontStyle, FontStyle.italic);
      expect(accent.fontWeight, FontWeight.w400);
      expect(accent.fontSize, 44);

      final numeral = GraphiteType.heroNumeral();
      expect(numeral.fontWeight, FontWeight.w200);
      expect(
        numeral.fontFeatures,
        contains(const FontFeature.tabularFigures()),
      );

      final mono = GraphiteType.monoIndex();
      expect(mono.fontSize, 12);
      expect(mono.fontFeatures, contains(const FontFeature.tabularFigures()));
    },
  );

  test(
    'GraphiteQueryTheme.dark uses flat modules and unfilled 6pt outlined fields',
    () {
      final theme = GraphiteQueryTheme.dark();
      expect(theme.brightness, Brightness.dark);
      expect(theme.scaffoldBackgroundColor, Colors.transparent);
      expect(theme.colorScheme.primary, GraphiteColors.teal);
      expect(theme.colorScheme.onPrimary, GraphiteColors.onTeal);
      expect(theme.colorScheme.surface, GraphiteColors.module);
      expect(theme.cardTheme.color, GraphiteColors.module);
      expect(theme.cardTheme.elevation, 0);
      expect(theme.dialogTheme.backgroundColor, GraphiteColors.module);
      expect(theme.dialogTheme.elevation, 0);
      expect(theme.bottomSheetTheme.backgroundColor, GraphiteColors.module);
      expect(theme.bottomSheetTheme.elevation, 0);
      expect(theme.inputDecorationTheme.filled, false);
      final border = theme.inputDecorationTheme.border as OutlineInputBorder;
      expect(border.borderRadius, BorderRadius.circular(GraphiteRadii.field));
      expect(border.borderSide.color, GraphiteColors.outline);
    },
  );

  testWidgets('Graphite Query widgets render and collapsible module toggles', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    var selectedMode = 'auto';
    var primaryPressed = false;

    await tester.pumpWidget(
      MaterialApp(
        theme: GraphiteQueryTheme.dark(),
        home: Stack(
          fit: StackFit.expand,
          children: [
            const GraphiteGridBackdrop(),
            Scaffold(
              body: Column(
                children: [
                  const GraphiteNavBar(title: 'Thread', showBack: false),
                  Expanded(
                    child: ListView(
                      padding: const EdgeInsets.all(GraphiteSpacing.margin),
                      children: [
                        const GraphiteAccentHeading(
                          leadingText: 'NEk0 ',
                          accentText: 'voice',
                          subtitle: 'Research thread',
                        ),
                        const SizedBox(height: 16),
                        StatefulBuilder(
                          builder: (context, setState) => GraphiteModule(
                            title: 'Voice Settings',
                            collapsible: true,
                            initiallyExpanded: false,
                            collapsedSummary: 'Collapsed summary line',
                            trailingMeta: '01',
                            child: Column(
                              children: [
                                const Text('Expanded body content'),
                                const SizedBox(height: 12),
                                GraphiteChipSelector<String>(
                                  selected: selectedMode,
                                  options: const [
                                    GraphiteChipOption(
                                      value: 'auto',
                                      label: 'Auto',
                                    ),
                                    GraphiteChipOption(
                                      value: 'gate',
                                      label: 'Gate',
                                    ),
                                  ],
                                  onChanged: (v) =>
                                      setState(() => selectedMode = v),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: 12),
                        const GraphiteLevelChart(
                          value: 0.72,
                          speaking: true,
                          noiseFrac: 0.25,
                          gateFrac: 0.45,
                        ),
                        const SizedBox(height: 12),
                        const GraphiteProgressLine(value: 0.5, accent: true),
                        const SizedBox(height: 12),
                        const GraphiteEmptyState(
                          title: 'Quiet terminal',
                          subtitle: '24pt drafting grid',
                        ),
                        const SizedBox(height: 12),
                        GraphitePillPair(
                          ghostLabel: 'Skip',
                          onGhost: () {},
                          primaryLabel: 'Start',
                          onPrimary: () => primaryPressed = true,
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(GraphiteSpacing.margin),
                    child: GraphiteFloatingDock(
                      children: [
                        GraphiteDockButton(
                          icon: Icons.mic_rounded,
                          color: GraphiteColors.teal,
                          showDot: true,
                          onTap: () {},
                        ),
                        GraphiteDockButton(
                          icon: Icons.volume_up_rounded,
                          color: GraphiteColors.ink,
                          onTap: () {},
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );

    expect(find.text('Collapsed summary line'), findsOneWidget);
    await tester.tap(find.text('Voice Settings'));
    await tester.pumpAndSettle();
    expect(find.text('Expanded body content'), findsOneWidget);

    await tester.tap(find.text('Start'));
    await tester.pump();
    expect(primaryPressed, isTrue);
  });

  testWidgets(
    'GraphitePillButton.compact sizes intrinsically inside AlertDialog actions',
    (tester) async {
      tester.view.physicalSize = const Size(600, 400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: GraphiteQueryTheme.dark(),
          home: Scaffold(
            body: AlertDialog(
              title: const Text('Close Univox'),
              buttonPadding: const EdgeInsets.symmetric(horizontal: 12),
              actionsOverflowButtonSpacing: 10,
              content: const Text('Hide to tray or quit?'),
              actions: [
                GraphitePillButton.compact(
                  label: 'Hide to tray',
                  variant: GraphitePillVariant.ghost,
                  onPressed: () {},
                ),
                GraphitePillButton.compact(
                  label: 'Quit',
                  variant: GraphitePillVariant.primary,
                  onPressed: () {},
                ),
              ],
            ),
          ),
        ),
      );

      final hideRect = tester.getRect(
        find.widgetWithText(GraphitePillButton, 'Hide to tray'),
      );
      final quitRect = tester.getRect(
        find.widgetWithText(GraphitePillButton, 'Quit'),
      );
      final dialogRect = tester.getRect(find.byType(Dialog));

      expect(hideRect.top, quitRect.top);
      expect(hideRect.width, lessThan(dialogRect.width * 0.7));
      expect(quitRect.width, lessThan(dialogRect.width * 0.7));
      expect(quitRect.left - hideRect.right, greaterThanOrEqualTo(12.0));
    },
  );

  testWidgets(
    'GraphitePillButton.compact adds vertical gap when AlertDialog overflows',
    (tester) async {
      tester.view.physicalSize = const Size(240, 400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: GraphiteQueryTheme.dark(),
          home: Scaffold(
            body: AlertDialog(
              insetPadding: const EdgeInsets.symmetric(horizontal: 12),
              buttonPadding: const EdgeInsets.symmetric(horizontal: 12),
              actionsOverflowButtonSpacing: 10,
              content: const Text('Confirm'),
              actions: [
                GraphitePillButton.compact(
                  label: 'Hide to system tray',
                  variant: GraphitePillVariant.ghost,
                  onPressed: () {},
                ),
                GraphitePillButton.compact(
                  label: 'Quit application',
                  variant: GraphitePillVariant.primary,
                  onPressed: () {},
                ),
              ],
            ),
          ),
        ),
      );

      final hideRect = tester.getRect(
        find.widgetWithText(GraphitePillButton, 'Hide to system tray'),
      );
      final quitRect = tester.getRect(
        find.widgetWithText(GraphitePillButton, 'Quit application'),
      );

      expect(quitRect.top, greaterThan(hideRect.bottom));
      expect(quitRect.top - hideRect.bottom, greaterThanOrEqualTo(10.0));
    },
  );

  testWidgets('GraphitePillPair keeps 50/50 equal width with 12pt gap', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 300);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: GraphiteQueryTheme.dark(),
        home: Scaffold(
          body: SizedBox(
            width: 300,
            child: GraphitePillPair(
              ghostLabel: 'Cancel',
              onGhost: () {},
              primaryLabel: 'Save',
              onPrimary: () {},
            ),
          ),
        ),
      ),
    );

    final cancelRect = tester.getRect(
      find.widgetWithText(GraphitePillButton, 'Cancel'),
    );
    final saveRect = tester.getRect(
      find.widgetWithText(GraphitePillButton, 'Save'),
    );

    expect(cancelRect.width, closeTo(saveRect.width, 0.01));
    expect(saveRect.left - cancelRect.right, closeTo(12.0, 0.01));
  });
}
