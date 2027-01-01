/// Tester mode (decision 281): a detailed log kept on the phone for the
/// people who want to help, sent to us by email when they choose.
///
/// Off by default (Settings › Help). On, every line the app prints (its
/// own `debugPrint`/`print` and the packages', through [zoned]), uncaught
/// errors, the socket and network states, app lifecycle and push wakes go
/// to `<support dir>/tester-logs/log-0.txt`, rolled over to `log-1.txt`
/// at [maxBytes], so at most two of them, and no line stays for much more
/// than two weeks ([trim]). Each line is scrubbed of phone numbers and keys
/// first. No log point carries message text, captions or file names. Off
/// deletes the files.
library vartalap.services.tester_log;

import 'dart:async';
import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path_provider/path_provider.dart';
import 'package:vartalap/services/crash_reports.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

class TesterLog {
  /// SharedPreferences flag; each engine reads it when it starts.
  static const prefKey = 'tester_mode';

  final Directory dir;

  /// Which engine writes: `app`, `wake` (a push) or `bg` (a job, live
  /// location, a notification button); they share the files.
  final String engine;

  /// Where `log-0.txt` rolls over.
  final int maxBytes;

  /// What [trim] calls old.
  static const maxAge = Duration(days: 7);

  /// Settings shows it; [add] writes only while it is true.
  final enabled = ValueNotifier<bool>(false);

  TesterLog(this.dir, {this.engine = 'app', this.maxBytes = 1 << 20});

  /// This engine's, once [install]ed.
  static TesterLog? instance;

  /// After [CrashReports.install], in every engine (initializeApp).
  static Future<void> install(
      {required String engine, String build = ''}) async {
    if (instance != null) return;
    final Directory files;
    try {
      files = await getApplicationSupportDirectory();
    } catch (_) {
      return; // nowhere to keep it: no tester mode
    }
    final prefs = await SharedPreferences.getInstance();
    final log = instance =
        TesterLog(Directory('${files.path}/tester-logs'), engine: engine)
          ..enabled.value = prefs.getBool(prefKey) ?? false;
    // Flutter's own errors reach the log through debugPrint; these are
    // the uncaught rest.
    final platform = PlatformDispatcher.instance.onError;
    PlatformDispatcher.instance.onError = (error, stack) {
      log.add('error', '$error\n$stack');
      return platform?.call(error, stack) ?? false;
    };
    if (engine == 'app') {
      log.trim();
      // the binding keeps it
      AppLifecycleListener(
          onStateChange: (state) => log.add('lifecycle', state.name));
    }
    unawaited(() async {
      final device = await (CrashReports.instance?.device() ??
              Future.value(<String, String>{}))
          .catchError((Object _) => <String, String>{});
      log.add('start', '${CrashReports.deviceLine(device)}, build $build');
    }());
  }

  /// Runs [body] with its prints (`debugPrint` ends in one) copied to the
  /// log: each engine's entry point runs in it.
  static R zoned<R>(R Function() body) => runZoned(
        body,
        zoneSpecification: ZoneSpecification(
          print: (self, parent, zone, line) {
            instance?.add('print', line);
            parent.print(zone, line);
          },
        ),
      );

  /// The socket's and the network's states; a failed connect with why.
  void watch(WsTransport ws, RestTransport rest) {
    ws.state.listen((state) {
      final failure = ws.failure;
      add(
        'ws',
        state == TransportState.disconnected && failure != null
            ? 'disconnected, ${failure.count} failed connects since '
                '${failure.since.toUtc().toIso8601String()}: ${failure.error}'
            : state.name,
      );
    });
    rest.state.listen((state) => add('network', state.name));
  }

  /// One line, scrubbed. Synchronous and never throws: it runs inside
  /// print. ponytail: a file open per line, fine for an app's log rate;
  /// buffer it if tester mode ever shows in a profile. Two engines rolling
  /// over at the same moment can drop a few lines.
  void add(String tag, String message) {
    if (!enabled.value) return;
    try {
      dir.createSync(recursive: true);
      final current = File('${dir.path}/log-0.txt');
      if (current.existsSync() && current.lengthSync() > maxBytes) {
        current.renameSync('${dir.path}/log-1.txt');
      }
      var text = scrub(message);
      if (text.length > 4000) text = '${text.substring(0, 4000)}…';
      current.writeAsStringSync(
        '${DateTime.now().toUtc().toIso8601String()} [$engine/$tag] $text\n',
        mode: FileMode.append,
      );
    } catch (_) {}
  }

  /// At each start of the app: a log that began over [maxAge] ago rolls over
  /// whatever its size, one that ended that long ago goes, and so does the
  /// copy [export] made, after a day for the email app to read it. Whole
  /// files only: another engine may be writing.
  void trim() {
    try {
      final now = DateTime.now();
      bool endedBefore(File f, Duration age) =>
          f.existsSync() && f.lastModifiedSync().isBefore(now.subtract(age));
      final previous = File('${dir.path}/log-1.txt');
      if (endedBefore(previous, maxAge)) previous.deleteSync();
      final copy = File('${dir.path}/vartalap-log.txt');
      if (endedBefore(copy, const Duration(days: 1))) copy.deleteSync();
      final current = File('${dir.path}/log-0.txt');
      if (!current.existsSync()) return;
      final file = current.openSync();
      final String start;
      try {
        start = String.fromCharCodes(file.readSync(32));
      } finally {
        file.closeSync();
      }
      final began = DateTime.tryParse(start.split(' ').first);
      if (began != null && began.isBefore(now.subtract(maxAge))) {
        current.renameSync(previous.path);
      }
    } catch (_) {}
  }

  /// Phone numbers, keys, link queries (a signed upload's signature) and
  /// file names out of [line]; a file keeps its extension.
  static String scrub(String line) => line
      .replaceAllMapped(RegExp(r'(https?://[^\s?#]+)\?[^\s,)]+'),
          (m) => '${m[1]}?…')
      .replaceAllMapped(
          RegExp(r'''(?<![\w/.:-])/(?:data|storage|sdcard|private|var)/'''
              r'''[^\s'",)]+'''), (m) {
        final name = m[0]!.split('/').last;
        final dot = name.lastIndexOf('.');
        return '<file${dot > 0 ? name.substring(dot) : ''}>';
      })
      .replaceAllMapped(
          RegExp(r'(wa\.me/|phone=|smsto:|sms:)\+?\d+'), (m) => '${m[1]}…')
      .replaceAll(RegExp(r'\+\d{8,15}'), '+…')
      .replaceAll(RegExp(r'\b[6-9]\d{9}\b'), '…')
      .replaceAll(RegExp(r'accesskey\.\S+'), 'accesskey.…')
      .replaceAll(RegExp(r'rt_[0-9a-f]{8,}'), 'rt_…')
      .replaceAll(RegExp(r'Bearer\s+\S+', caseSensitive: false), 'Bearer …');

  /// On keeps logging from now; off stops and deletes the files.
  Future<void> setEnabled(bool on) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(prefKey, on);
    enabled.value = on;
    if (on) {
      add('tester', 'Tester mode on');
    } else {
      try {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      } catch (_) {}
    }
  }

  /// Both files in one, oldest first, to attach; null when nothing was
  /// logged yet.
  File? export() {
    try {
      final bytes = [
        for (final name in ['log-1.txt', 'log-0.txt'])
          if (File('${dir.path}/$name').existsSync())
            ...File('${dir.path}/$name').readAsBytesSync(),
      ];
      if (bytes.isEmpty) return null;
      return File('${dir.path}/vartalap-log.txt')..writeAsBytesSync(bytes);
    } catch (_) {
      return null;
    }
  }
}

/// A failure the app caught (and told the person about), in the log: what
/// was being done and the error. One that is neither the network nor the
/// server saying no also says where it came from.
void logFailure(String what, Object error, [StackTrace? stack]) {
  final plain = isNetworkError(error) || error is AuthClientException;
  final where = plain || stack == null
      ? ''
      : '\n${stack.toString().split('\n').take(6).join('\n')}';
  debugPrint('$what failed: $error$where');
}

/// No answer came (offline, a dropped connection, a timeout), as against
/// the server answering no.
bool isNetworkError(Object e) =>
    e is SocketException ||
    e is HttpException ||
    e is TlsException ||
    e is http.ClientException ||
    e is TimeoutException;

/// "Couldn't [action]." with "Check your connection" only when it was the
/// network: a refusal said so sent people looking at their Wi-Fi.
String couldNot(String action, Object e) => isNetworkError(e)
    ? "Couldn't $action. Check your connection and try again."
    : "Couldn't $action. Try again.";
