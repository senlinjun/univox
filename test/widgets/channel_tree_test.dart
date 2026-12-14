import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:univox/l10n/generated/app_localizations.dart';
import 'package:univox/models/channel.dart';
import 'package:univox/models/client.dart';
import 'package:univox/widgets/channel_tree.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget wrapTree({
    required List<TsChannel> channels,
    required List<TsClient> clients,
    int? ownClientId,
    int? selectedChannelId,
    ValueChanged<TsChannel>? onChannelTap,
  }) {
    return ProviderScope(
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(
          body: ChannelTree(
            serverName: 'Test Server',
            channels: channels,
            clients: clients,
            ownClientId: ownClientId,
            selectedChannelId: selectedChannelId,
            onChannelTap: onChannelTap ?? (_) {},
          ),
        ),
      ),
    );
  }

  group('ChannelTree self visibility', () {
    const rootLobby = TsChannel(id: 1, name: 'Lobby', parentId: 0);
    const emptyParent = TsChannel(id: 2, name: 'Rooms', parentId: 0);
    const subRoom = TsChannel(id: 3, name: 'Room A', parentId: 2, order: 0);

    testWidgets('renders own client under a root channel when connected', (
      tester,
    ) async {
      await tester.pumpWidget(
        wrapTree(
          channels: const [rootLobby, emptyParent, subRoom],
          clients: const [TsClient(id: 10, nickname: 'Me', channelId: 1)],
          ownClientId: 10,
          selectedChannelId: 1,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Lobby'), findsOneWidget);
      expect(find.text('Me'), findsOneWidget);
    });

    testWidgets(
      'auto-expands empty parent channels when own client starts in a sub-channel',
      (tester) async {
        await tester.pumpWidget(
          wrapTree(
            channels: const [rootLobby, emptyParent, subRoom],
            clients: const [TsClient(id: 10, nickname: 'Me', channelId: 3)],
            ownClientId: 10,
            selectedChannelId: 3,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Rooms'), findsOneWidget);
        expect(find.text('Room A'), findsOneWidget);
        expect(find.text('Me'), findsOneWidget);
      },
    );

    testWidgets(
      'auto-expands path when own client arrives or moves into a sub-channel',
      (tester) async {
        // Initially connected in Lobby (sub-channel Room A is hidden under empty parent Rooms).
        await tester.pumpWidget(
          wrapTree(
            channels: const [rootLobby, emptyParent, subRoom],
            clients: const [TsClient(id: 10, nickname: 'Me', channelId: 1)],
            ownClientId: 10,
            selectedChannelId: 1,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Room A'), findsNothing);

        // Move own client into Room A (e.g. server-driven move without tapping parent).
        await tester.pumpWidget(
          wrapTree(
            channels: const [rootLobby, emptyParent, subRoom],
            clients: const [TsClient(id: 10, nickname: 'Me', channelId: 3)],
            ownClientId: 10,
            selectedChannelId: 3,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Room A'), findsOneWidget);
        expect(find.text('Me'), findsOneWidget);
      },
    );

    testWidgets(
      're-expands a channel that was manually collapsed, emptied, and then joined',
      (tester) async {
        // Rooms starts with Room A empty and another user inside Rooms itself.
        await tester.pumpWidget(
          wrapTree(
            channels: const [rootLobby, emptyParent],
            clients: const [
              TsClient(id: 10, nickname: 'Me', channelId: 1),
              TsClient(id: 20, nickname: 'Bob', channelId: 2),
            ],
            ownClientId: 10,
            selectedChannelId: 1,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Bob'), findsOneWidget);

        // Manually collapse Rooms via its arrow icon (second arrow: Lobby is first, Rooms is second).
        await tester.tap(find.byIcon(Icons.keyboard_arrow_down).at(1));
        await tester.pumpAndSettle();
        expect(find.text('Bob'), findsNothing);

        // Bob leaves Rooms so Rooms is now empty (no arrow, canCollapse == false).
        await tester.pumpWidget(
          wrapTree(
            channels: const [rootLobby, emptyParent],
            clients: const [TsClient(id: 10, nickname: 'Me', channelId: 1)],
            ownClientId: 10,
            selectedChannelId: 1,
          ),
        );
        await tester.pumpAndSettle();

        // Tap Rooms to join it, then update roster with self inside Rooms.
        await tester.tap(find.text('Rooms'));
        await tester.pumpWidget(
          wrapTree(
            channels: const [rootLobby, emptyParent],
            clients: const [TsClient(id: 10, nickname: 'Me', channelId: 2)],
            ownClientId: 10,
            selectedChannelId: 2,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Me'), findsOneWidget);
      },
    );
  });
}
