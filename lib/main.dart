import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:local_notifier/local_notifier.dart';
import 'package:media_kit/media_kit.dart';
import 'package:window_manager/window_manager.dart';

import 'l10n/generated/app_localizations.dart';
import 'models/app_locale.dart';
import 'models/background_settings.dart';
import 'plugins/plugin_manager.dart';
import 'screens/home_screen.dart';
import 'services/sfx_pack_service.dart';
import 'theme/graphite_query_tokens.dart';
import 'theme/graphite_query_widgets.dart';
import 'widgets/desktop_window_scope.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  // Re-apply the active voice pack persisted in the private documents
  // directory (built-in samples remain active without one).
  await SfxPackService.init();
  // Desktop: intercept the window close button so DesktopWindowScope can
  // ask whether to quit or hide to the tray. The close handling itself
  // needs providers, so it lives in that widget once the app is running.
  if (!Platform.isAndroid) {
    await windowManager.ensureInitialized();
    await windowManager.setPreventClose(true);
    // System toasts (e.g. pokes). On Windows requireCreate registers the
    // Start-Menu shortcut / AUMID the toast API needs. Best-effort: a
    // desktop session without a notification service must not block startup.
    try {
      await localNotifier.setup(
        appName: 'Univox',
        shortcutPolicy: ShortcutPolicy.requireCreate,
      );
    } catch (e) {
      // Toasts stay unavailable; in-app surfacing still works.
    }
  }
  runApp(const ProviderScope(child: TeamSpeakApp()));
}

class TeamSpeakApp extends ConsumerStatefulWidget {
  const TeamSpeakApp({super.key});

  @override
  ConsumerState<TeamSpeakApp> createState() => _TeamSpeakAppState();
}

class _TeamSpeakAppState extends ConsumerState<TeamSpeakApp> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      ref.read(pluginManagerProvider.notifier).init();
    });
  }

  @override
  Widget build(BuildContext context) {
    final locale = ref.watch(localeProvider);
    return MaterialApp(
      title: 'TeamSpeak',
      debugShowCheckedModeBanner: false,
      locale: locale,
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      theme: GraphiteQueryTheme.dark(),
      // App-wide custom background: 24pt drafting grid canvas -> optional image
      // -> dim overlay -> real content. Flat #1F1F1F modules keep text crisp
      // even over bright wallpapers.
      builder: (context, child) {
        return Consumer(
          builder: (context, ref, _) {
            final settings = ref.watch(backgroundSettingsProvider);
            final path = settings.path;
            return Stack(
              fit: StackFit.expand,
              children: [
                // Own repaint boundary so the static background keeps a
                // stable retained raster layer: Impeller has been seen to
                // drop the wallpaper texture after route transitions until
                // some later rebuild re-rasterizes the root layer.
                RepaintBoundary(
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      const GraphiteGridBackdrop(),
                      if (path != null)
                        Image.file(
                          File(path),
                          fit: BoxFit.cover,
                          // Baked into the image paint itself — a wrapping
                          // Opacity widget would add a separate opacity
                          // layer that Impeller can drop after transitions.
                          opacity: AlwaysStoppedAnimation(settings.opacity),
                          cacheWidth: _backgroundCacheWidth(context),
                          errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                        ),
                      if (path != null)
                        ColoredBox(
                          color: Color.fromRGBO(0, 0, 0, settings.dim),
                        ),
                    ],
                  ),
                ),
                if (child != null) child,
              ],
            );
          },
        );
      },
      home: const DesktopWindowScope(child: HomeScreen()),
    );
  }

  /// Decode the wallpaper at roughly screen resolution instead of full
  /// camera size (a 12 MP photo would otherwise sit decoded in memory).
  static int _backgroundCacheWidth(BuildContext context) {
    final mq = MediaQuery.of(context);
    final px = (mq.size.width * mq.devicePixelRatio).round();
    if (px < 720) return 720;
    if (px > 1440) return 1440;
    return px;
  }
}
