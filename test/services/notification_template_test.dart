/// A push wake without Flutter (NativeWake.kt) posts its notifications through
/// the same plugin as the app, from res/raw/notifications.json: what the app
/// hands the plugin, with the parts that differ left out. This holds the file to
/// what the app does now; UPDATE_TEMPLATE=1 writes it anew.
library vartalap.services.notification_template_test;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vartalap/services/asset_cache.dart';
import 'package:vartalap/services/notifications.dart';
import 'package:vartalap_store/vartalap_store.dart';

const _self = 'a00000001', _asha = 'b00000001', _ravi = 'c00000001';
const _dm = 'd0000000000000000000000000000001', _trip = 'g1';
final _file = File('android/app/src/main/res/raw/notifications.json');

void main() {
  testWidgets('what Kotlin posts is what the app would', (tester) async {
    sqfliteFfiInit();
    SharedPreferences.setMockInitialValues({});
    final posted = <Map<Object?, Object?>>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('dexterous.com/flutter/local_notifications'),
        (call) async {
      if (call.method == 'show') posted.add(call.arguments as Map);
      return null;
    });
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    final said = await tester.runAsync(() async {
      final dir = await Directory.systemTemp.createTemp('template');
      await File('${dir.path}/photo').writeAsBytes([1]);
      AssetCache.dirProvider = () async => dir;
      final store = await ChatStore.open(path: inMemoryDatabasePath);
      final notifications = MessageNotifications(
          store: () => store,
          selfUserId: () => _self,
          plugin: FlutterLocalNotificationsPlugin(),
          onScreen: () => false);
      await notifications.afterWake(null); // "New activity"
      await store.upsertContact(
          userId: _asha, username: 'asha', avatarUrl: 'photo#a2V5', nowMs: 0);
      await store.upsertContact(userId: _ravi, username: 'ravi', nowMs: 0);
      await store.insertChannel(
          channelId: _dm, kind: 'one_to_one', ownerUserId: _asha, createdAt: 0);
      await store.insertChannelMember(
          channelId: _dm, userId: _asha, role: 'member', joinedAt: 0);
      await store.insertChannel(
          channelId: _trip,
          kind: 'group',
          ownerUserId: _asha,
          createdAt: 0,
          name: 'Trip',
          avatarUrl: 'photo#a2V5');
      for (final (n, channel, from) in [
        (1, _dm, _asha),
        (2, _dm, _asha),
        (3, _trip, _asha),
        (4, _trip, _asha),
        (5, _trip, _ravi),
      ]) {
        await store.applyInboundMessage(
          localUserId: _self,
          channelId: channel,
          opId: 'op$n',
          messageId: 'm$n',
          senderUserId: from,
          body: 'line $n',
          contentType: null,
          attachments: n == 2 ? Uint8List.fromList([1]) : null,
          forwardSource: null,
          replyToMessageId: null,
          clientTimestampMs: n,
          serverTimestampMs: n,
          nowMs: n,
          timerSec: n == 2 ? 60 : null,
        );
      }
      await store.db.insert('invites', {
        'channel_id': _dm,
        'to_user': _self,
        'from_user': _ravi,
        'created_at': 1,
      });
      await notifications.showUnread();
      await store.close();
      await dir.delete(recursive: true);
      return _template(posted);
    });
    const pretty = JsonEncoder.withIndent('  ');
    if (Platform.environment['UPDATE_TEMPLATE'] == '1') {
      _file.writeAsStringSync('${pretty.convert(said)}\n');
    }
    expect(jsonDecode(jsonEncode(said)), jsonDecode(_file.readAsStringSync()),
        reason: 'the app posts otherwise now: UPDATE_TEMPLATE=1, then see that '
            'NativeWake.kt still fills in all that differs');
  });
}

/// [posted] without what differs from one to the next, which NativeWake.kt
/// fills in. Two chats must then be the same.
Map<String, Object?> _template(List<Map<Object?, Object?>> posted) {
  final out = <String, Object?>{};
  for (final args in posted) {
    final it =
        jsonDecode(jsonEncode(args)) as Map<String, dynamic>; // a deep copy
    final android = it['platformSpecifics'] as Map<String, dynamic>;
    final name = switch (it['id']) {
      1 => 'wake',
      2 => 'summary',
      3 => 'chat',
      4 => 'invites',
      final other => throw StateError('no template for id $other'),
    };
    if (name != 'wake') it['body'] = '';
    if (name == 'invites') it['title'] = '';
    if (name == 'chat') {
      it['title'] = it['payload'] = android['tag'] = '';
      android['timeoutAfter'] = null;
      out['photoSource'] ??= android['largeIconBitmapSource'];
      expect(android.remove('largeIconBitmapSource'), out['photoSource']);
      expect(android.remove('largeIcon'), endsWith('/photo'));
      final style = android['styleInformation'] as Map<String, dynamic>;
      style['conversationTitle'] = null;
      style['groupConversation'] = false;
      final lines = (style['messages'] as List).cast<Map<String, dynamic>>();
      for (final line in lines) {
        line['text'] = '';
        line['timestamp'] = 0;
        final person = line['person'] as Map<String, dynamic>;
        person['key'] = person['name'] = '';
        if (person.remove('icon') != null) {
          out['iconSource'] ??= person['iconSource'];
        }
        person.remove('iconSource');
        expect(line, lines.first);
      }
      style['messages'] = [lines.first];
    }
    if (out[name] case final before?) expect(it, before);
    out[name] = it;
  }
  expect(out.keys.toSet(), {
    'wake',
    'summary',
    'chat',
    'invites',
    'photoSource',
    'iconSource',
  });
  return out;
}
