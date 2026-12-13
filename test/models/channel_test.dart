import 'package:flutter_test/flutter_test.dart';

import 'package:univox/models/channel.dart';

TsChannel ch(int id, {int parentId = 0, int order = 0}) =>
    TsChannel(id: id, name: 'c$id', parentId: parentId, order: order);

void main() {
  group('TsChannel.resolveOrder', () {
    test('orders TS3 siblings along predecessor-id linked list', () {
      // Chain: 5 (order 0) -> 2 (after 5) -> 9 (after 2) -> 1 (after 9)
      final siblings = [
        ch(9, order: 2),
        ch(1, order: 9),
        ch(5, order: 0),
        ch(2, order: 5),
      ];
      expect(TsChannel.resolveOrder(siblings).map((c) => c.id), [5, 2, 9, 1]);
    });

    test('orders dangling heads and places cycle tails after chains', () {
      // Heads (!ids.contains(order)): 5 (order 0), then dangling 8 (order 99).
      // Cycle tail sorted by (order, id): 3 (order 2), then 2 (order 3).
      final siblings = [
        ch(8, order: 99),
        ch(3, order: 2),
        ch(2, order: 3),
        ch(5, order: 0),
      ];
      expect(TsChannel.resolveOrder(siblings).map((c) => c.id), [5, 8, 3, 2]);
    });

    test('orders VoxCore siblings numerically by (order, id)', () {
      final siblings = [
        ch(9, order: 2),
        ch(5, order: 0),
        ch(2, order: 1),
        ch(1, order: 2),
      ];
      expect(
        TsChannel.resolveOrder(siblings, linkedList: false).map((c) => c.id),
        [5, 2, 1, 9],
      );
    });

    test('ties on numeric order fall back to ascending channel id', () {
      final siblings = [ch(10, order: 0), ch(3, order: 0), ch(7, order: 0)];
      expect(
        TsChannel.resolveOrder(siblings, linkedList: false).map((c) => c.id),
        [3, 7, 10],
      );
    });

    test('empty and single-element lists pass through', () {
      expect(TsChannel.resolveOrder(const []), isEmpty);
      expect(TsChannel.resolveOrder([ch(4)]).map((c) => c.id), [4]);
      expect(
        TsChannel.resolveOrder([ch(4)], linkedList: false).map((c) => c.id),
        [4],
      );
    });
  });

  group('TsChannel.fromJson', () {
    test('applies defaults for every optional field', () {
      final c = TsChannel.fromJson({'id': 3, 'name': 'Lobby', 'parent_id': 0});
      expect(c.topic, '');
      expect(c.hasPassword, isFalse);
      expect(c.clientCount, 0);
      expect(c.order, 0);
      expect(c.isDefault, isFalse);
      expect(c.permissionHints, 0);
      expect(c.neededTalkPower, 0);
      expect(c.maxClients, -1);
      expect(c.isPermanent, isFalse);
      expect(c.isSemiPermanent, isFalse);
      expect(c.description, '');
      expect(c.maxFamilyClients, -1);
      expect(c.deleteDelay, 0);
      expect(c.isTemporary, isTrue);
    });

    test('reads every provided field', () {
      final c = TsChannel.fromJson({
        'id': 3,
        'name': 'Private',
        'parent_id': 1,
        'topic': 't',
        'has_password': true,
        'client_count': 2,
        'order': 7,
        'is_default': true,
        'permission_hints': 5,
        'needed_talk_power': 10,
        'max_clients': 8,
        'is_permanent': true,
        'is_semi_permanent': true,
        'description': 'd',
        'max_family_clients': 0,
        'delete_delay': 30,
      });
      expect(c.topic, 't');
      expect(c.hasPassword, isTrue);
      expect(c.clientCount, 2);
      expect(c.order, 7);
      expect(c.isDefault, isTrue);
      expect(c.permissionHints, 5);
      expect(c.neededTalkPower, 10);
      expect(c.maxClients, 8);
      expect(c.isPermanent, isTrue);
      expect(c.isSemiPermanent, isTrue);
      expect(c.description, 'd');
      expect(c.maxFamilyClients, 0);
      expect(c.deleteDelay, 30);
      expect(c.isTemporary, isFalse);
    });
  });

  test('permission getters decode hint bits', () {
    // join=1, fileUpload=64, fileDownload=128.
    final c = TsChannel(
      id: 1,
      name: 'a',
      parentId: 0,
      permissionHints: 1 | 64 | 128,
    );
    expect(c.canJoin, isTrue);
    expect(c.canFileUpload, isTrue);
    expect(c.canFileDownload, isTrue);
    expect(c.canModify, isFalse);
    expect(c.canDelete, isFalse);
    expect(c.canFileBrowse, isFalse);
    expect(c.canModifyPermissions, isFalse);
  });
}
