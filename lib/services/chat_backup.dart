/// Chat backup (decision 344): the account's chats, and if the user wants
/// their photos and files, in one file they keep, on the phone or in a
/// cloud app, locked with a password only they know. ChatBackup.kt writes
/// and reads it; the server never hears of it.
library vartalap.services.chat_backup;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show ValueNotifier, listEquals;
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vartalap/services/asset_cache.dart';
import 'package:vartalap/services/tester_log.dart';
import 'package:vartalap_crypto/vartalap_crypto.dart' show parseAttachmentUrl;
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_store/vartalap_store.dart';

const int kBackupPasswordMin = 8;

/// A file the user picked to write to or read from. [place]: the app that
/// keeps it ("Drive"). [onPhone]: in this phone's own storage, so lost with
/// it. [kept]: Android lets us back to it later.
typedef BackupPlace = ({
  String uri,
  String name,
  String? place,
  int? bytes,
  bool onPhone,
  bool kept
});

/// Backup as this account has it set up.
class BackupConfig {
  final String uri;
  final String name;
  final String? place;

  /// [BackupPlace.onPhone].
  final bool onPhone;

  /// Photos, videos, voice notes and files too.
  final bool media;

  /// Days between the backups made by themselves, as the user chose (346);
  /// 0: only when they tap Back up now.
  final int days;

  /// May it run by itself over mobile data (347)? Else it waits for Wi-Fi.
  final bool mobileData;

  /// The last one that was written: when, and how big.
  final int? lastMs;
  final int? lastBytes;

  /// Why the one after it failed ([PlatformException.code]); null: it did not.
  final String? failed;

  const BackupConfig({
    required this.uri,
    required this.name,
    this.place,
    this.onPhone = false,
    this.media = false,
    this.days = 1,
    this.mobileData = true,
    this.lastMs,
    this.lastBytes,
    this.failed,
  });

  factory BackupConfig.fromJson(Map<String, dynamic> j) => BackupConfig(
        uri: j['uri'] as String,
        name: j['name'] as String,
        place: j['place'] as String?,
        onPhone: j['onPhone'] as bool? ?? false,
        media: j['media'] as bool? ?? false,
        days: j['days'] as int? ?? backupDays(j['media'] as bool? ?? false),
        mobileData: j['mobileData'] as bool? ?? !(j['media'] as bool? ?? false),
        lastMs: j['lastMs'] as int?,
        lastBytes: j['lastBytes'] as int?,
        failed: j['failed'] as String?,
      );

  Map<String, dynamic> toJson() => {
        'uri': uri,
        'name': name,
        'place': place,
        'onPhone': onPhone,
        'media': media,
        'days': days,
        'mobileData': mobileData,
        'lastMs': lastMs,
        'lastBytes': lastBytes,
        'failed': failed,
      };

  /// Failing for long enough that the user should hear of it.
  bool overdue(int nowMs) =>
      days > 0 &&
      failed != null &&
      nowMs - (lastMs ?? 0) > Duration(days: days + 2).inMilliseconds;
}

/// The schedule a backup starts with: photos and files make it big.
int backupDays(bool media) => media ? 7 : 1;

/// A backup opened with its password: what is in it, and what opens the rest.
class OpenedBackup {
  final BackupPlace place;
  final Uint8List _header;
  final Uint8List _master;
  final Map<String, dynamic> _manifest;
  OpenedBackup._(this.place, this._header, this._master, this._manifest);

  DateTime get made =>
      DateTime.fromMillisecondsSinceEpoch(_manifest['made'] as int);
  int get messages => _manifest['messages'] as int;
  int get files => _manifest['files'] as int;
}

/// Why a backup cannot be restored, for the user.
class BackupException implements Exception {
  final String message;
  const BackupException(this.message);
  @override
  String toString() => message;
}

class WrongPassword implements Exception {
  const WrongPassword();
}

const _channel = MethodChannel('vartalap/backup');

// The header: 'VRTLBK01', scrypt's log2 n, r and p, its salt (16), the
// file's own salt (32), and 16 bytes that tell a wrong password from a
// damaged file.
final _magic = ascii.encode('VRTLBK01');
const _headerLength = 8 + 3 + 16 + 32 + 16;

/// 32 MiB, three times over (OWASP's n = 2^15, r = 8, p = 3).
const _scrypt = (logN: 15, r: 8, p: 3);

Uint8List _hmac(List<int> key, String what, [List<int> more = const []]) =>
    Uint8List.fromList(
        Hmac(sha256, key).convert([...utf8.encode(what), ...more]).bytes);

Uint8List _random(int n) {
  final r = Random.secure();
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

class ChatBackup {
  final String userId;
  final ChatStore store;

  /// The groups the server has us in, after adding them here; null when it
  /// could not be asked.
  final Future<Set<String>?> Function() serverGroups;
  final FlutterSecureStorage _storage;
  final DateTime Function() _now;
  final Future<bool> Function() _onWifi;

  ChatBackup({
    required this.userId,
    required this.store,
    required this.serverGroups,
    FlutterSecureStorage? storage,
    DateTime Function()? now,
    Future<bool> Function()? onWifi,
  })  : _storage = storage ??
            const FlutterSecureStorage(
                aOptions: AndroidOptions(resetOnError: false)),
        _now = now ?? DateTime.now,
        _onWifi = onWifi ?? _wifi;

  static Future<bool> _wifi() async =>
      (await Connectivity().checkConnectivity())
          .contains(ConnectivityResult.wifi);

  /// Null while backup is off.
  final ValueNotifier<BackupConfig?> config = ValueNotifier(null);

  /// How far a backup or a restore has got; null when none runs.
  final ValueNotifier<double?> progress = ValueNotifier(null);

  /// [progress] from 0, towards [total] bytes.
  void _startAt(int total) {
    progress.value = 0;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'progress' && total > 0 && progress.value != null) {
        progress.value = min(1, (call.arguments as int) / total);
      }
    });
  }

  String get _prefKey => 'v3.backup.$userId';
  String get _secretKey => 'v3.backup.key.$userId';

  /// How it was set up. Never in the way of the account opening: settings
  /// that do not read are backup turned off.
  Future<void> load() async {
    try {
      final saved = (await SharedPreferences.getInstance()).getString(_prefKey);
      if (saved == null) return;
      config.value =
          BackupConfig.fromJson(jsonDecode(saved) as Map<String, dynamic>);
    } catch (e, st) {
      logFailure('Backup settings', e, st);
    }
  }

  Future<void> _save(BackupConfig c) async {
    config.value = c;
    await (await SharedPreferences.getInstance())
        .setString(_prefKey, jsonEncode(c.toJson()));
  }

  // ---- setting it up --------------------------------------------------

  /// Where to keep the backup, picked by the user; null when they backed out.
  /// Named for when it was made, so it is not taken for another one; no
  /// colon, which an SD card does not allow.
  Future<BackupPlace?> pickNew() => _pick('create',
      'Vartalap chats ${DateFormat('yyyy-MM-dd HH.mm').format(_now())}.vartalapbackup');

  Future<BackupPlace?> pickExisting() => _pick('open', null);

  Future<BackupPlace?> _pick(String method, String? name) async {
    final m = await _channel.invokeMapMethod<String, Object?>(method, name);
    if (m == null) return null;
    return (
      uri: m['uri'] as String,
      name: m['name'] as String? ?? 'Backup',
      place: m['place'] as String?,
      bytes: m['bytes'] as int?,
      onPhone: m['onPhone'] as bool? ?? false,
      kept: m['kept'] as bool,
    );
  }

  static BackupConfig _at(BackupPlace place,
          {required bool media,
          required int days,
          required bool mobileData,
          int? lastMs,
          int? lastBytes}) =>
      BackupConfig(
        uri: place.uri,
        name: place.name,
        place: place.place,
        onPhone: place.onPhone,
        media: media,
        days: days,
        mobileData: mobileData,
        lastMs: lastMs,
        lastBytes: lastBytes,
      );

  Future<void> turnOn(String password, BackupPlace place,
      {bool media = false}) async {
    await setPassword(password);
    await _save(
        _at(place, media: media, days: backupDays(media), mobileData: !media));
  }

  /// From the next backup on. Kept as the key it makes, never as it is, so
  /// backups go on without asking for it.
  Future<void> setPassword(String password) async {
    final salt = _random(16);
    await _keep(
        salt,
        await _derive(password, salt,
            logN: _scrypt.logN, r: _scrypt.r, p: _scrypt.p));
  }

  Future<void> _keep(List<int> salt, List<int> master) => _storage.write(
      key: _secretKey, value: base64Encode([...salt, ...master]));

  Future<void> setPlace(BackupPlace place) async {
    final was = config.value!;
    await _save(_at(place,
        media: was.media, days: was.days, mobileData: was.mobileData));
    if (was.uri != place.uri) await _channel.invokeMethod('release', was.uri);
  }

  /// Leaves the schedule as it is: the user chose it. Photos coming in
  /// turn mobile data off, so the first big backup is not a surprise on the
  /// phone bill; the user can turn it back on.
  Future<void> setMedia(bool media) =>
      _change(media: media, mobileData: media ? false : null);

  /// [BackupConfig.days].
  Future<void> setDays(int days) => _change(days: days);

  /// [BackupConfig.mobileData].
  Future<void> setMobileData(bool on) => _change(mobileData: on);

  Future<void> _change({bool? media, int? days, bool? mobileData}) async {
    final c = config.value!;
    await _save(BackupConfig(
      uri: c.uri,
      name: c.name,
      place: c.place,
      onPhone: c.onPhone,
      media: media ?? c.media,
      days: days ?? c.days,
      mobileData: mobileData ?? c.mobileData,
      lastMs: c.lastMs,
      lastBytes: c.lastBytes,
      failed: c.failed,
    ));
  }

  /// The file stays where it is, and still opens with its password.
  Future<void> turnOff() async {
    final was = config.value;
    config.value = null;
    await (await SharedPreferences.getInstance()).remove(_prefKey);
    await _storage.delete(key: _secretKey);
    if (was != null) await _channel.invokeMethod('release', was.uri);
  }

  // ---- backing up -----------------------------------------------------

  Future<void>? _running;
  DateTime? _triedAt;

  /// The backup that is due, if one is: on every start and return to the
  /// app, on Wi-Fi unless the user lets it use mobile data. A failure is kept for the
  /// settings page and the chat list to show, and tried again in an hour.
  ///
  /// ponytail: only while the app is open, so nothing has to survive Android
  /// stopping it half way; a job of its own if people stop opening a chat app
  /// for days and lose what came meanwhile.
  Future<void> runIfDue() async {
    final c = config.value;
    final now = _now();
    if (c == null ||
        c.days == 0 ||
        _running != null ||
        now.millisecondsSinceEpoch - (c.lastMs ?? 0) <
            Duration(days: c.days).inMilliseconds ||
        now.difference(_triedAt ?? DateTime(0)) < const Duration(hours: 1) ||
        !c.mobileData && !await _onWifi()) {
      return;
    }
    try {
      await run(keepScreenOn: false);
    } catch (_) {
      // in [BackupConfig.failed], and in the log
    }
  }

  /// Writes a backup now. Throws what went wrong.
  ///
  /// ponytail: over the last one, as a cloud app gives us the one file and
  /// no folder. A write cut short costs that copy until the next, which
  /// comes as soon as the app is open again; the phone has it all meanwhile.
  Future<void> run({bool keepScreenOn = true}) =>
      _running ??= _run(keepScreenOn).whenComplete(() => _running = null);

  Future<void> _run(bool keepScreenOn) async {
    _triedAt = _now();
    _startAt(0);
    final chats = await _tempFile();
    try {
      final secret = base64Decode((await _storage.read(key: _secretKey)) ?? '');
      if (secret.length != 48) throw PlatformException(code: 'no_password');
      final messages = await store.writeBackup(chats.path);
      final (files, bytes) =
          config.value!.media ? await mediaFiles() : (<String, String>{}, 0);
      _startAt(bytes + await chats.length());
      final madeMs = _now().millisecondsSinceEpoch;
      final manifest = {
        'version': 1,
        'user': userId,
        'schema': schemaVersion,
        'made': madeMs,
        'messages': messages,
        'files': files.length,
        'media': config.value!.media,
        'days': config.value!.days,
        'mobileData': config.value!.mobileData,
        'assets': (await AssetCache.dirProvider()).path,
      };
      final (salt, master) = (secret.sublist(0, 16), secret.sublist(16));
      final header = _header(salt, master);
      final size = await _channel.invokeMethod<int>('write', {
        'uri': config.value!.uri,
        'header': header,
        'key': _fileKey(master, header),
        'manifest': jsonEncode(manifest),
        'chats': chats.path,
        'files': files,
        'keepScreenOn': keepScreenOn,
      });
      await _result(lastMs: madeMs, lastBytes: size);
    } catch (e, st) {
      logFailure('Chat backup', e, st);
      await _result(failed: e is PlatformException ? e.code : 'failed');
      rethrow;
    } finally {
      progress.value = null;
      if (await chats.exists()) await chats.delete();
    }
  }

  Future<void> _result({int? lastMs, int? lastBytes, String? failed}) async {
    final c = config.value;
    if (c == null) return; // turned off meanwhile
    await _save(BackupConfig(
      uri: c.uri,
      name: c.name,
      place: c.place,
      onPhone: c.onPhone,
      media: c.media,
      days: c.days,
      mobileData: c.mobileData,
      lastMs: lastMs ?? c.lastMs,
      lastBytes: lastBytes ?? c.lastBytes,
      failed: failed,
    ));
  }

  /// The photos and files the backed-up chats have on this phone, by their
  /// name in a backup, and their size together. One not downloaded yet is
  /// not here to be backed up.
  Future<(Map<String, String>, int)> mediaFiles() async {
    final rows = [
      for (final r in await store.backupAttachments()) r.attachments
    ];
    final assets = (await AssetCache.dirProvider()).path;
    final imported = (await AssetCache.importedDir(userId)).path;
    return Isolate.run(() => _filesOf(rows, assets, imported));
  }

  static (Map<String, String>, int) _filesOf(
      List<List<int>> rows, String assets, String imported) {
    final files = <String, String>{};
    var bytes = 0;
    for (final row in rows) {
      for (final a in pb.ChatPayload.fromBuffer(row).attachments) {
        final String name, path;
        if (a.url.startsWith('$imported/')) {
          name = 'imported/${a.url.substring(imported.length + 1)}';
          path = a.url;
        } else if (a.url.isEmpty || a.url.contains('/')) {
          continue; // not up yet, or on another server
        } else {
          final object = parseAttachmentUrl(a.url).object;
          name = 'media/$object';
          path = '$assets/$object';
        }
        final file = File(path);
        if (files.containsKey(name) || !file.existsSync()) continue;
        files[name] = path;
        bytes += file.lengthSync();
      }
    }
    return (files, bytes);
  }

  // ---- restoring ------------------------------------------------------

  /// Opens the backup at [place]. Throws [WrongPassword], or a
  /// [BackupException] saying why it is not one for this account.
  Future<OpenedBackup> open(BackupPlace place, String password) async {
    final Uint8List header;
    try {
      header = (await _channel.invokeMethod<Uint8List>(
          'header', {'uri': place.uri, 'length': _headerLength}))!;
    } on PlatformException catch (e) {
      throw BackupException(e.code == 'damaged' // too short for a header
          ? "This isn't a Vartalap backup."
          : restoreError(e.code));
    }
    if (!listEquals(header.sublist(0, 8), _magic)) {
      throw const BackupException("This isn't a Vartalap backup.");
    }
    final salt = header.sublist(11, 27);
    final Uint8List master;
    try {
      master = await _derive(password, salt,
          logN: header[8], r: header[9], p: header[10]);
    } on PlatformException {
      throw const BackupException('Update Vartalap to open this backup.');
    }
    if (!listEquals(header.sublist(59), _check(master))) {
      throw const WrongPassword();
    }
    final Map<String, dynamic> manifest;
    try {
      manifest = jsonDecode(
          utf8.decode((await _channel.invokeMethod<Uint8List>('manifest', {
        'uri': place.uri,
        'header': header,
        'key': _fileKey(master, header),
      }))!)) as Map<String, dynamic>;
    } on PlatformException catch (e) {
      throw BackupException(restoreError(e.code));
    }
    if (manifest['user'] != userId) {
      throw const BackupException('This backup is of another account. Sign in '
          'with the phone number it was made with.');
    }
    if (manifest['version'] != 1 ||
        (manifest['schema'] as int) > schemaVersion) {
      throw const BackupException('Update Vartalap to open this backup.');
    }
    return OpenedBackup._(place, header, master, manifest);
  }

  /// Adds [backup]'s chats to the ones here ([ChatStore.mergeBackup]) and
  /// returns how many messages that were. With backup off, it goes on from
  /// here into the same file with the same password, as on the old phone.
  Future<int> restore(OpenedBackup backup) async {
    _startAt(backup.place.bytes ?? 0);
    final chats = await _tempFile();
    final assets = (await AssetCache.dirProvider()).path;
    try {
      await _channel.invokeMethod<int>('read', {
        'uri': backup.place.uri,
        'header': backup._header,
        'key': _fileKey(backup._master, backup._header),
        'chats': chats.path,
        'assets': assets,
        'user': userId,
      });
      final added = await store.mergeBackup(
        chats.path,
        selfUserId: userId,
        serverGroups: await serverGroups(),
        nowMs: _now().millisecondsSinceEpoch,
      );
      await _moveImported(backup._manifest['assets'] as String, assets);
      if (config.value == null && backup.place.kept) {
        await _keep(backup._header.sublist(11, 27), backup._master);
        final media = backup._manifest['media'] as bool;
        await _save(_at(backup.place,
            media: media,
            days: backup._manifest['days'] as int? ?? backupDays(media),
            mobileData: backup._manifest['mobileData'] as bool? ?? !media,
            lastMs: _now().millisecondsSinceEpoch,
            lastBytes: backup.place.bytes));
      }
      return added;
    } on PlatformException catch (e, st) {
      logFailure('Restore backup', e, st);
      throw BackupException(restoreError(e.code));
    } finally {
      progress.value = null;
      if (await chats.exists()) await chats.delete();
    }
  }

  /// An imported chat's files (decision 342) are named by their whole path,
  /// which is another one in another build of the app.
  Future<void> _moveImported(String from, String to) async {
    if (from == to) return;
    final rows = await store.db.query('messages',
        columns: const ['message_id', 'attachments'],
        where: "message_state = 'imported' AND attachments IS NOT NULL");
    for (final r in rows) {
      final p = pb.ChatPayload.fromBuffer(r['attachments'] as List<int>);
      var moved = false;
      for (final a in p.attachments.where((a) => a.url.startsWith('$from/'))) {
        a.url = '$to${a.url.substring(from.length)}';
        moved = true;
      }
      if (!moved) continue;
      await store.setMessageAttachments(
          messageId: r['message_id'] as String, attachments: p.writeToBuffer());
    }
  }

  static String restoreError(String code) => switch (code) {
        'damaged' => 'This backup is damaged and cannot be opened.',
        'gone' => "Vartalap can't open this file. Pick it again.",
        'no_space' => "There isn't enough space on this phone to restore it.",
        _ => "Couldn't read the backup. Check your connection and try again.",
      };

  // ---- the lock -------------------------------------------------------

  static Future<Uint8List> _derive(String password, List<int> salt,
          {required int logN, required int r, required int p}) async =>
      (await _channel.invokeMethod<Uint8List>('scrypt', {
        'password': utf8.encode(password),
        'salt': Uint8List.fromList(salt),
        'n': logN < 31 ? 1 << logN : 0,
        'r': r,
        'p': p,
        'length': 32,
      }))!;

  static Uint8List _check(List<int> master) =>
      _hmac(master, 'vartalap backup check').sublist(0, 16);

  static Uint8List _header(List<int> salt, List<int> master) =>
      Uint8List.fromList([
        ..._magic, _scrypt.logN, _scrypt.r, _scrypt.p, //
        ...salt, ..._random(32), ..._check(master),
      ]);

  /// Its own for each file, from the random part of [header]; and [header]
  /// changed in any way opens nothing.
  static Uint8List _fileKey(List<int> master, List<int> header) =>
      _hmac(master, 'vartalap backup file', header);

  static Future<File> _tempFile() async => File(
      '${(await getTemporaryDirectory()).path}/backup-${DateTime.now().microsecondsSinceEpoch}.db');
}
