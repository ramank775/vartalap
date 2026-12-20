/// A WhatsApp chat export put into a 1:1 chat (decision 342). It stays on
/// this phone: nothing of it is sent, and the other person does not see it.
library vartalap.services.whatsapp_import;

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' show min;

import 'package:crypto/crypto.dart';
import 'package:fixnum/fixnum.dart' as fixnum;
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter/services.dart';
import 'package:vartalap/services/asset_cache.dart';
import 'package:vartalap/services/chat_service.dart';
import 'package:vartalap/services/whatsapp_chat.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_store/vartalap_store.dart';

/// A chat export another app shared: the name it came under and where its
/// text was copied to (WhatsAppExport.kt).
typedef WaExport = ({String name, String textPath});

/// How many of an import's files are copied, and of how many; (0, 0)
/// while there are none to copy.
final ValueNotifier<(int, int)> unpacked = ValueNotifier((0, 0));

const _share = MethodChannel('vartalap/share');

/// [path], an export's text, read off the UI isolate; null when it is not
/// a WhatsApp chat.
Future<WaChat?> readWhatsAppChat(String path, {bool? dayFirst}) =>
    Isolate.run(() => parseWhatsAppChat(
        utf8.decode(File(path).readAsBytesSync(), allowMalformed: true),
        dayFirst: dayFirst));

/// Puts [export] into the chat of [self] with [peer]. [mine]: the name
/// [self] goes by in it, null when they never wrote; everyone else in it is
/// [peer]. Answers how many messages it added, or filled in with the file a
/// first import did not have. Throws [PlatformException] `no_space`
/// or `unreadable` with nothing added.
Future<int> importWhatsAppChat(
  ChatService chat,
  WaChat export, {
  required String self,
  required String peer,
  required String peerName,
  required String? mine,
}) async {
  final channelId = await chat.startDirectMessage(
      localUserId: self, peerUserId: peer, peerName: peerName);
  final dir = (await AssetCache.importedDir(self, channelId)).path;
  final have = await chat.importedWithMedia(channelId);
  final nowMs = DateTime.now().millisecondsSinceEpoch;

  List<MessageRow> rows(Map<String, Map<Object?, Object?>> files) =>
      importedRows(export,
          channelId: channelId,
          self: self,
          peer: peer,
          mine: mine,
          nowMs: nowMs,
          dir: dir,
          files: files);
  final plain = await Isolate.run(() => rows(const {}));
  final names = {
    for (final (i, m) in export.messages.indexed)
      if (m.file case final f? when !have.contains(plain[i].messageId)) f,
  };
  unpacked.value = (0, names.length);
  if (names.isEmpty) return chat.importMessages(channelId, plain);

  final found = await _share.invokeListMethod<Map<Object?, Object?>>(
          'unpack', {'dir': dir, 'names': names.toList()}) ??
      const <Map<Object?, Object?>>[];
  final files = {for (final f in found) '${f['name']}': f};
  return chat.importMessages(channelId, await Isolate.run(() => rows(files)));
}

/// [export]'s messages as rows, in its order. [files]: what the Android
/// side said of each file it copied into [dir], by name.
List<MessageRow> importedRows(
  WaChat export, {
  required String channelId,
  required String self,
  required String peer,
  required String? mine,
  required int nowMs,
  String dir = '',
  Map<String, Map<Object?, Object?>> files = const {},
}) {
  final rows = <MessageRow>[];
  final sameTime = <int, int>{}, same = <String, int>{};
  for (final m in export.messages) {
    final author = m.author == mine ? self : peer;
    // Android exports only the minute: messages of one time keep their
    // order by a millisecond each.
    final time = m.at.millisecondsSinceEpoch;
    final nth = sameTime[time] = (sameTime[time] ?? -1) + 1;
    final at = min(time + nth, nowMs);
    // The id is made of what the message is, so the same chat imported
    // again is the same rows. To the minute, and not of a file's name:
    // an export without the media does not say it.
    final what = '$channelId|$author|${time ~/ 60000}|'
        '${m.media ? 'media' : m.text}';
    final again = same[what] = (same[what] ?? -1) + 1;

    final file = files[m.file];
    final mime = file == null ? 'text/plain' : mimeForPath(m.file!);
    rows.add(MessageRow(
      messageId: _idOf('$what|$again'),
      channelId: channelId,
      authorUserId: author,
      body: file == null ? m.text : m.caption,
      // WhatsApp records voice messages as .opus, and nothing else.
      contentType: m.file?.toLowerCase().endsWith('.opus') == true &&
              file != null
          ? kVoiceNoteType
          : mime,
      replyToMessageId: null,
      clientTimestampMs: at,
      serverTimestampMs: at,
      state: MessageState.imported,
      stateUpdatedAt: nowMs,
      isEdited: m.edited,
      lastEditMs: null,
      tombstoned: false,
      tombstonePendingUntil: null,
      attachments: file == null
          ? null
          : pb.ChatPayload(attachments: [
              pb.Attachment(
                url: '$dir/${m.file}',
                filename: m.file,
                mimeType: mime,
                sizeBytes: fixnum.Int64(file['bytes'] as int? ?? 0),
                width: file['width'] as int? ?? 0,
                height: file['height'] as int? ?? 0,
                durationMs: file['durationMs'] as int? ?? 0,
                thumbnail: file['thumbnail'] as List<int>?,
              ),
            ]).writeToBuffer(),
    ));
  }
  return rows;
}

/// [what]'s hash as a UUID of version 8, "made another way": never taken
/// for a message id the app mints, which are version 7.
String _idOf(String what) {
  final h = sha256.convert(utf8.encode(what)).toString();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-8${h.substring(13, 16)}-'
      '8${h.substring(17, 20)}-${h.substring(20, 32)}';
}
