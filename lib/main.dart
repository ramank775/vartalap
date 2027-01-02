/// v3 app entry.
///
/// Boots the v3 service graph: config → store → auth → transports →
/// scheduler → chat service → inbound receiver. Picks the root widget
/// based on two flags:
///
/// 1. `v3_consent_accepted` (SharedPreferences) — show the destructive-
///    relaunch screen on first v3 launch over leftover v2 data.
/// 2. [AuthService.isLoggedIn] — show the intro/login flow or the
///    chat list.
library vartalap.main;

import 'dart:async';
import 'dart:convert' show base64Decode;
import 'dart:io';
import 'dart:isolate';
import 'dart:math' show min;
import 'dart:ui' show DartPluginRegistrant, IsolateNameServer;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:connectivity_plus_platform_interface/connectivity_plus_platform_interface.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart'
    show NotificationResponse;
import 'package:image_picker_android/image_picker_android.dart';
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show DatabaseException;
import 'package:vartalap/config/config_store.dart';
import 'package:vartalap/screens/battery/background_access.dart';
import 'package:vartalap/screens/chat/chat.dart';
import 'package:vartalap/screens/chat/share_to.dart';
import 'package:vartalap/screens/chats/chats.dart';
import 'package:vartalap/screens/contact_info/contact_info.dart';
import 'package:vartalap/screens/home/home.dart';
import 'package:vartalap/screens/invites/invites.dart';
import 'package:vartalap/services/asset_cache.dart';
import 'package:vartalap/utils/coalesced.dart';
import 'package:vartalap/utils/username_link.dart';
import 'package:vartalap/screens/login/choose_username.dart';
import 'package:vartalap/screens/login/discoverability.dart';
import 'package:vartalap/screens/login/introduction.dart';
import 'package:vartalap/screens/login/push_onboarding.dart';
import 'package:vartalap/screens/settings/backup.dart';
import 'package:vartalap/screens/startup/crypto_locked.dart';
import 'package:vartalap/screens/startup/destructive_reset_consent.dart';
import 'package:vartalap/screens/update/app_update.dart';
import 'package:vartalap/services/account_db.dart';
import 'package:vartalap/services/auth_service.dart';
import 'package:vartalap/services/chat_backup.dart';
import 'package:vartalap/services/chat_service.dart';
import 'package:vartalap/services/crash_reports.dart';
import 'package:vartalap/services/tester_log.dart';
import 'package:vartalap/services/device_contacts.dart';
import 'package:vartalap/services/live_location.dart';
import 'package:vartalap_core/vartalap_core.dart';
import 'package:vartalap_crypto/vartalap_crypto.dart';
import 'package:vartalap/services/message_crypto.dart';
import 'package:vartalap/services/native_wake.dart';
import 'package:vartalap/services/notifications.dart';
import 'package:vartalap/services/v2_archive.dart';
import 'package:vartalap/services/push_service.dart';
import 'package:vartalap/services/wake_client.dart';
import 'package:vartalap/theme/theme.dart';
import 'package:vartalap/widgets/Inherited/app_services.dart';
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_sync/vartalap_sync.dart';
import 'package:vartalap_transport/vartalap_transport.dart';
import 'package:workmanager/workmanager.dart' hide BackoffPolicy;
import 'package:workmanager/workmanager.dart' as wm show BackoffPolicy;

final ConfigStore configStore = ConfigStore();

/// How long each part of this engine's start took, for the tester log: a
/// push to a closed app waits for all of it (docs/TICK_LATENCY.md).
class _StartSteps {
  final int at = DateTime.now().millisecondsSinceEpoch;
  final _watch = Stopwatch()..start();
  final _took = StringBuffer();

  void done(String step) {
    _took.write(' $step=${_watch.elapsedMilliseconds}');
    _watch.reset();
  }

  @override
  String toString() => 'dart=$at$_took';
}

// Each entry point runs in TesterLog.zoned: tester mode logs its prints
// (decision 281).
void main(List<String> args) => TesterLog.zoned(() => _main(args));

Future<void> _main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  // The system photo picker (redacts GPS, no storage permission) for
  // photos *and* videos; the plugin's default is a generic file browser.
  final picker = ImagePickerPlatform.instance;
  if (picker is ImagePickerAndroid) picker.useAndroidPhotoPicker = true;
  // A distributor starts this entrypoint in a background engine to
  // deliver a wake (`unifiedpush` README). Everything the wake needs —
  // pull `/sync/pending`, post the notifications — is wired by
  // initializeApp (no WS there: the app's own engine has it); there is no UI to run, so we stop short
  // of runApp and let the callback fire.
  // LiveLocationService (Kotlin) starts this entrypoint in an engine of
  // its own: it hands over each position, which goes out from here, app
  // closed or not (SYNC_PROTOCOL §21). It must not take the push inbox.
  if (args.contains('--live-location')) {
    final services = await initializeApp(background: true, pushEvents: false);
    handleLiveLocationCalls(
        flush: () => services.sendQueued(within: const Duration(seconds: 10)));
    await LiveLocationPlatform.ready();
    return;
  }
  final background = args.contains('--unifiedpush-bg');
  final services = await initializeApp(background: background);
  if (background) return showWakesMedia(args, services.store);

  runApp(App(services: services));
}

/// The WorkManager jobs. [AppServices.scheduleSend]'s runs once there is
/// network, sends what was left over https, and stays queued (with
/// WorkManager's backoff) while anything is. [AppServices.schedulePoll]'s
/// is the periodic check for messages (decision 201).
@pragma('vm:entry-point')
void backgroundJob() {
  Workmanager()
      .executeTask((task, _) => TesterLog.zoned(() => _backgroundTask(task)));
}

Future<bool> _backgroundTask(String task) async {
  DartPluginRegistrant.ensureInitialized();
  // The app on screen has its socket, and says itself what came.
  if (IsolateNameServer.lookupPortByName(_onScreenPort) != null) return true;
  final services = await initializeApp(background: true, pushEvents: false);
  if (task != AppServices._pollJob) {
    return services.sendQueued(scheduleRest: false);
  }
  if (services.store == null) {
    // Signed out (or locked): nothing to check until the app is back.
    await Workmanager().cancelByUniqueName(AppServices._pollJob);
    return true;
  }
  await services.pullPendingSync();
  await services.notifications.showUnread();
  await services.sendQueued();
  return true;
}

/// Registered while the app is on screen, so a job in a second engine of
/// the same process leaves the work to it.
const _onScreenPort = 'vartalap.on_screen';

/// The app's own engine, while it runs: it takes a notification's
/// buttons, so its screens and socket see what they did.
const _actionPort = 'vartalap.notification_action';

/// A chat notification's Mark as read or Reply
/// ([MessageNotifications.act]). The plugin runs this in an engine of its
/// own, app running or not. A running app takes it over; otherwise this
/// engine opens the account and sends like a WorkManager job (decision
/// 200), with the send job queued first in case Android freezes it.
@pragma('vm:entry-point')
Future<void> notificationAction(NotificationResponse r) =>
    // One at a time: this engine stays for the process, and two taps in
    // a row would share, and close, one database.
    _lastAction = _lastAction
        .then((_) => TesterLog.zoned(() => _notificationAction(r)))
        .catchError((Object e) => debugPrint('Notification action: $e'));

Future<void> _lastAction = Future.value();

Future<void> _notificationAction(NotificationResponse r) async {
  DartPluginRegistrant.ensureInitialized();
  final app = IsolateNameServer.lookupPortByName(_actionPort);
  if (app != null) {
    final taken = ReceivePort();
    app.send([r.actionId, r.payload, r.input, taken.sendPort]);
    // a dead engine's name can outlive it: no answer, do it here
    final ok = await taken.first
        .timeout(const Duration(seconds: 2), onTimeout: () => false);
    taken.close();
    if (ok == true) return;
  }
  // ponytail: a fresh service graph per tap, as a WorkManager job has;
  // its engine stays for the process, so a few objects stay with it.
  final services = await initializeApp(background: true, pushEvents: false);
  if (services.store == null) return;
  try {
    await services.notifications.act(services.chatService,
        action: r.actionId, channelId: r.payload, input: r.input);
    await services.scheduleSend(delay: const Duration(seconds: 15));
    await services.sendQueued(within: const Duration(seconds: 8));
  } finally {
    await services.closeAccount();
  }
}

/// Bundle of long-lived services wired up at app boot. Passed to the
/// root widget through an InheritedWidget ([AppServicesProvider]) so
/// screens can pull out just the pieces they need.
class AppServices {
  final AuthClient authClient;
  final AuthService authService;
  final WsTransport wsTransport;
  final RestTransport restTransport;

  /// What the account's chat ops go out on: [wsTransport], or in a
  /// background engine, which has no socket, [OpsTransport].
  final Transport opTransport;
  final PushService pushService;
  final MessageNotifications notifications;
  final bool consentAccepted;

  /// False until the user has answered the push chooser once (decision
  /// 6 first-run onboarding). Only ever gates the prompt.
  final bool pushPromptSeen;

  /// Where each account's database lives ([accountDbPath]).
  final String dbDir;

  /// [ChatStore.open]; tests hand back in-memory stores.
  final Future<ChatStore> Function(String path, String userId) openDb;

  // The signed-in account's half of the graph: its own database
  // (AUTH_CONTRACT §8.4), the scheduler draining its outbound queue, the
  // service over both, and [inboundReceiver]. Built by [openAccount] at
  // login (or boot, for a restored session), torn down by [closeAccount]
  // at logout. Null while no one is signed in.
  String? _userId;
  ChatStore? store;

  /// The open account's chat backup (decision 344); null in a push wake's
  /// engine.
  ChatBackup? backup;

  /// Just signed in, with nothing of the account on this phone: it may be
  /// in a backup ([RestoreOfferScreen]). In memory only; Settings has it too.
  bool offerRestore = false;
  E2eeRecordStore? cryptoRecords;
  MessageCrypto? crypto;
  SyncScheduler? scheduler;

  /// The account whose crypto records would not open (a lost or unreadable
  /// wrapping key). Its store stays closed and the app shows
  /// [CryptoLockedScreen] until [retryAccount] or [resetCrypto] opens it.
  final cryptoLocked = ValueNotifier<String?>(null);

  /// The account whose database would not open (locked, a full disk), and
  /// why: the app shows [CryptoLockedScreen], with Report for Reset, until
  /// [retryAccount] opens it.
  final openFailed = ValueNotifier<OpenFailure?>(null);

  /// Unset until the first [openAccount]. [closeAccount] leaves the last
  /// one in place, over its closed store, so a widget built while the
  /// logout is still landing reads nothing rather than throwing.
  late ChatService chatService;

  /// Every account's scheduler AUTH_FAILUREs, in one stream that outlives
  /// them (see [SyncScheduler.authFailures]).
  final _authFailures = StreamController<void>.broadcast();
  Stream<void> get authFailures => _authFailures.stream;

  /// Inbound WS_PUSH fanout applier. Null pre-login: it's constructed
  /// by [rebuildInboundReceiverForUser] from [openAccount]
  /// because it needs the authenticated `user_id` for the §5.4 "don't
  /// bump unread on own message" rule. Pre-login push frames would
  /// have no session to target anyway (WS can't connect without a
  /// token), so we drop the window.
  InboundReceiver? inboundReceiver;

  AppServices({
    required this.authClient,
    required this.authService,
    required this.wsTransport,
    required this.restTransport,
    Transport? opTransport,
    required this.pushService,
    required this.notifications,
    required this.consentAccepted,
    required this.pushPromptSeen,
    required this.dbDir,
    this.openDb = _openDb,
  }) : opTransport = opTransport ?? wsTransport;

  static Future<ChatStore> _openDb(String path, String userId) =>
      ChatStore.open(path: path, selfUserId: userId);

  /// Open [userId]'s own database and start what reads and writes it.
  /// [AuthService.onLogin] at login, `initializeApp` for a restored session.
  Future<void> openAccount(String userId, {bool adoptGroups = true}) async {
    try {
      await _openAccount(userId, adoptGroups: adoptGroups);
    } catch (e, st) {
      openFailed.value = (userId: userId, error: e, stack: st);
      rethrow;
    }
  }

  Future<void> _openAccount(String userId, {required bool adoptGroups}) async {
    await closeAccount();
    final path = accountDbPath(dbDir, userId);
    final isNew = !await File(path).exists();
    final store = await openDb(path, userId);
    offerRestore = adoptGroups && isNew;
    try {
      cryptoRecords = await authService.openCryptoRecords(store.db, userId);
    } on DatabaseException {
      // Not the keys: no reason to offer starting encryption over.
      await store.close();
      rethrow;
    } catch (e) {
      // Never a crash on every launch: the user decides (a wake just skips).
      debugPrint('Crypto records unavailable: $e');
      await store.close();
      cryptoLocked.value = userId;
      openFailed.value = null;
      return;
    }
    await store.initSyncPointer(freshSyncPointer(authClient.signedInAt));
    final crypto = MessageCrypto(
      crypto: E2eeCrypto(
        db: store.db,
        records: cryptoRecords!,
        selfUserId: userId,
        selfDeviceId: authClient.deviceId!,
        directory: authClient.getDeviceKeys,
        claim: (user, device, generation) => authClient
            .claimDeviceKeys(user, deviceId: device, generation: generation),
      ),
      store: store,
      ws: opTransport,
      selfUserId: userId,
    );
    // Trim 4: derived DM ops name their peer on the wire, which is
    // relative to the signed-in user.
    final scheduler = SyncScheduler(
      store: store,
      wsTransport: opTransport,
      restTransport: restTransport,
      backoff: ExponentialJitterBackoff(),
      clock: Clock.system,
    )
      ..selfUserId = userId
      ..seal = crypto.seal;
    crypto.tick = scheduler.tickSoon;
    final core = _core = _openCore(path, userId, cryptoRecords!.wrappingKey);
    scheduler.sendBy(core.then((core) => crypto.core = core.ask), authClient.ask);
    restTransport.quicker = (since, headers) async {
      final said = await (await core).fetch({
        'url': authClient.baseUrl.origin,
        // as NativeWake.kt has them, whose connection it may go on with
        'headers': {...headers, ...configStore.appBuild.headers},
        'since': since,
      });
      for (final line in said['log'] as List) {
        debugPrint('$line');
      }
      final page = said['page'] as String?;
      return page == null
          ? null
          : (page: base64Decode(page), again: said['again'] == true);
    };
    LiveLocation.instance = LiveLocation(
        store: store, selfUserId: userId, tick: scheduler.tickSoon);
    // The server keeps an envelope 30 days; so does the re-send log.
    final now = DateTime.now();
    final monthAgo =
        now.subtract(const Duration(days: 30)).millisecondsSinceEpoch;
    unawaited(core
        .then((core) => core.ask({
              'forgetSent': {
                'before': monthAgo,
                'now': now.millisecondsSinceEpoch,
              }
            }))
        .then((_) {},
            onError: (Object _) => crypto.crypto.forgetSentBefore(monthAgo)));
    scheduler.authFailures.listen(_authFailures.add);
    await scheduler.start();
    _userId = userId;
    this.store = store;
    this.crypto = crypto;
    this.scheduler = scheduler;
    // The op_id generator carries the user_id bits (SPIKE_B_SYNC §4).
    chatService = ChatService(
      store: store,
      scheduler: scheduler,
      authClient: authClient,
      wsTransport: wsTransport,
      uuidGen: Uuid7Gen(userIdBits: _parseUserIdOrZero(userId)),
      clock: Clock.system,
    )
      ..onRead = notifications.cancelChat
      ..crypto = crypto
      ..startExpiry();
    await chatService.loadPrivacy();
    await rebuildInboundReceiverForUser(userId, adoptGroups: adoptGroups);
    // A push wake has seconds; the foreground publishes.
    if (adoptGroups) unawaited(publishKeys());
    if (adoptGroups) {
      // Best effort: without it pushes come the slower way.
      unawaited(allowNativeWake(
        userId: userId,
        dbPath: path,
        assets: '$dbDir/assets',
        api: authClient.baseUrl,
        build: configStore.appBuild.build,
      ).catchError(
          (Object e) => debugPrint('Native wake not set up: $e')));
      unawaited(_relinkSentOnce(userId));
      final backup = this.backup = ChatBackup(
        userId: userId,
        store: store,
        serverGroups: () => _adoptServerGroups(authClient, inboundReceiver),
      );
      await backup.load();
      backUpSoon();
    }
    // Last: the screen behind these is built from what was opened here.
    cryptoLocked.value = null;
    openFailed.value = null;
  }

  Future<Core>? _core;

  /// The Rust core over the same database. It throws where there is none
  /// (only Android has it) and where it is switched off: Dart sends then.
  Future<Core> _openCore(String db, String userId, Uint8List key) async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(kNativeWakeOffKey) ?? false) {
      throw StateError('switched off in Tester mode');
    }
    return Core.open(
        db: db, user: userId, device: authClient.deviceId!, key: key);
  }

  /// [ensureKeysPublished] for the open account. Best effort: the next
  /// open or username change tries again.
  Future<void> publishKeys() async {
    final store = this.store;
    final records = cryptoRecords;
    if (store == null || records == null || authService.username == null) {
      return;
    }
    try {
      await ensureKeysPublished(store.db, records, authClient, core: _ownKeys);
    } catch (e) {
      debugPrint('Key publish failed: $e');
    }
  }

  Future<E2eeKeyUpload?> _ownKeys({required bool more}) async {
    try {
      final said = await (await _core!).ask({
        'keys': {'now': DateTime.now().millisecondsSinceEpoch, 'more': more}
      });
      return E2eeKeyUpload.fromJson(said['upload'] as Map<String, dynamic>);
    } catch (e) {
      debugPrint('Keys without the core: $e');
      return null;
    }
  }

  /// Our groups, invites, connections and blocks (decision 219) as the
  /// server has them. Refused until there is a username (AUTH_CONTRACT
  /// §2.4), so a signup asks once it lands. Until the first answer every
  /// chat looks connected and offers a composer the server refuses, so
  /// with [ifMissing] (a username, a socket up) it asks only for that one.
  Future<void> mirrorServer({bool ifMissing = false}) async {
    final receiver = inboundReceiver;
    if (receiver == null || authService.username == null) return;
    try {
      if (ifMissing && await chatService.connectedUsers() != null) return;
      unawaited(_adoptServerGroups(authClient, receiver));
      await chatService.refreshConnections();
    } catch (e) {
      debugPrint('refreshConnections failed: $e');
    }
  }

  /// [AuthService.onLogout]: stop everything that writes to the account's
  /// database (the socket's frames, inbound applies, the scheduler,
  /// delivery receipts), then close it. The file stays for the next
  /// sign-in unless [erase] (account deleted).
  Future<void> closeAccount({bool erase = false}) async {
    final store = this.store;
    if (store == null) return;
    final userId = _userId!;
    this.store = null;
    cryptoRecords = null;
    LiveLocation.instance = null;
    final crypto = this.crypto;
    this.crypto = null;
    _userId = null;
    // Frames still arriving on this session's socket are this account's;
    // the next login starts it again.
    await wsTransport.stop();
    _pullRetry?.cancel();
    final receiver = inboundReceiver;
    inboundReceiver = null;
    chatService.bindTypingSource(null);
    chatService.bindDeliverySource(null);
    chatService.stopPresence();
    await chatService.stopExpiry();
    await receiver?.stop();
    await scheduler?.stop();
    scheduler = null;
    await _core?.then((core) => core.close()).catchError((Object _) {});
    _core = null;
    _backupTimer?.cancel();
    final backup = this.backup;
    this.backup = null;
    await crypto?.crypto.close();
    await store.close();
    if (erase) {
      await deleteAccountDb(dbDir, userId);
      await AssetCache.deleteImported(userId);
      await backup?.turnOff().catchError((Object _) {});
    }
  }

  /// The backup that is due ([ChatBackup.runIfDue]), once the app has
  /// settled: reading all the chats would slow its first seconds down.
  void backUpSoon() {
    _backupTimer?.cancel();
    _backupTimer = backup?.config.value == null
        ? null
        : Timer(const Duration(seconds: 30), () => backup?.runIfDue());
  }

  Timer? _backupTimer;

  /// Files sent by builds that did not keep hold of them
  /// ([AssetCache.keepSent]), found again: once an account.
  Future<void> _relinkSentOnce(String userId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = 'v3.sent_files_linked.$userId';
      if (prefs.getBool(key) ?? false) return;
      final found = await chatService.relinkSentFiles();
      await prefs.setBool(key, true);
      if (found > 0) debugPrint('Sent files: found $found again');
    } catch (e) {
      debugPrint('Sent files: not looked for: $e'); // the next start tries
    }
  }

  /// [CryptoLockedScreen]'s Try again.
  Future<void> retryAccount() async {
    final userId = cryptoLocked.value ?? openFailed.value?.userId;
    if (userId == null) return;
    try {
      await openAccount(userId);
    } catch (e) {
      debugPrint('Account not opened: $e'); // the screen says why
      return;
    }
    if (store != null) unawaited(pullPendingSync());
  }

  /// [CryptoLockedScreen]'s Reset: this phone's crypto records and key go,
  /// so the account opens as a new E2EE identity. Its chats stay.
  Future<void> resetCrypto() async {
    final userId = cryptoLocked.value;
    if (userId == null) return;
    final store = await openDb(accountDbPath(dbDir, userId), userId);
    try {
      await authService.resetCryptoRecords(store.db, userId);
    } finally {
      await store.close();
    }
    await retryAccount();
  }

  /// One push can ask for many: the push plugin hands each new background
  /// engine its last 20 wakes again (seen: 7 pulls at once).
  late final _pull = Coalesced(_pullOnce);
  Timer? _pullRetry;
  int _unanswered = 0;

  /// Unanswered, it asks again while the socket is up: live messages
  /// flow meanwhile. With no socket, the next connect pulls.
  Future<int> _pullOnce() async {
    var answered = true;
    final pulled = await pullPendingPages(
        restTransport, wsTransport, inboundReceiver,
        onUnanswered: () => answered = false);
    _pullRetry?.cancel();
    if (answered) {
      _unanswered = 0;
    } else {
      // 5, 10, 20, 40, then every 60 s
      _pullRetry =
          Timer(Duration(seconds: min(60, 5 << min(_unanswered++, 4))), () {
        if (wsTransport.currentState == TransportState.connected) {
          unawaited(pullPendingSync());
        }
      });
    }
    return pulled;
  }

  /// Pull whatever the server holds for us ([pullPendingPages]).
  /// Returns how many frames the server handed over.
  Future<int> pullPendingSync() => _pull();

  /// A background engine's sends: the delivery receipts for what it
  /// pulled, then the queue, until nothing is due within 3 s (a send cut
  /// off is tried again after 1 s, then 2) or [within] runs out.
  /// True when nothing is left; otherwise, with [scheduleRest], the rest
  /// waits for [scheduleSend].
  Future<bool> sendQueued({
    Duration within = const Duration(seconds: 20),
    bool scheduleRest = true,
  }) async {
    final store = this.store;
    final scheduler = this.scheduler;
    if (store == null || scheduler == null) return true;
    try {
      await chatService.queueDeliveryReceiptsNow();
      scheduler.tickSoon();
      final deadline = DateTime.now().add(within);
      // ponytail: polls; Google holds the next push back until this is over.
      // Give the scheduler a "drained" signal if it shows in a profile.
      while (DateTime.now().isBefore(deadline) &&
          await store.hasUnsentOps(
              dueBy: DateTime.now().millisecondsSinceEpoch + 3000)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      if (!await store.hasUnsentOps()) return true;
    } catch (e) {
      debugPrint('Background send failed: $e');
    }
    if (scheduleRest) await scheduleSend();
    return false;
  }

  /// Queue [backgroundJob]'s send for once there is network. [delay] lets a
  /// live app's own socket finish first. Kept if already queued.
  Future<void> scheduleSend({Duration delay = Duration.zero}) async {
    try {
      await Workmanager().registerOneOffTask(
        _sendJob,
        _sendJob,
        initialDelay: delay,
        constraints: Constraints(networkType: NetworkType.connected),
        existingWorkPolicy: ExistingWorkPolicy.keep,
        backoffPolicy: wm.BackoffPolicy.exponential,
      );
    } catch (e) {
      // No WorkManager (desktop, tests): sends wait for the app.
      debugPrint('Send job not scheduled: $e');
    }
  }

  static const _sendJob = 'send-queued';

  /// The periodic check for messages (decision 201): every 15 minutes
  /// while push is not working, hourly behind it in case it quietly
  /// stops. Android stretches both while the phone sleeps, unless the app
  /// is left out of battery optimization ([askBackgroundAccess]).
  Future<void> schedulePoll({required bool pushWorks}) async {
    try {
      await Workmanager().registerPeriodicTask(
        _pollJob,
        _pollJob,
        frequency: pushWorks
            ? const Duration(hours: 1)
            : const Duration(minutes: 15),
        constraints: Constraints(networkType: NetworkType.connected),
        existingWorkPolicy: ExistingPeriodicWorkPolicy.update,
      );
    } catch (e) {
      debugPrint('Message check not scheduled: $e');
    }
  }

  static const _pollJob = 'check-messages';

  /// Stop any previous receiver and construct + start a fresh one
  /// bound to [userIdHex]. Called on every login so the new session's
  /// user_id flows into [InboundReceiver.localUserId] before any push
  /// frame can apply.
  Future<void> rebuildInboundReceiverForUser(
    String userIdHex, {
    bool adoptGroups = true,
  }) async {
    final prev = inboundReceiver;
    inboundReceiver = null;
    chatService.bindTypingSource(null);
    chatService.bindDeliverySource(null);
    notifications.bindSource(null);
    if (prev != null) {
      await prev.stop();
    }
    final next = InboundReceiver(
      store: store!,
      pushes: wsTransport.pushes,
      localUserId: userIdHex,
      resolveProfile: (userId) => _resolveContactProfile(authClient, userId),
      resolveGroup: (channelId) async {
        final json = await authClient.getChannel(channelId);
        return json == null ? null : groupRosterFromJson(json);
      },
      open: crypto!.open,
      applied: crypto!.applied,
      undecryptable: crypto!.requestResend,
      liveLocation: LiveLocation.instance?.apply,
      // Media visibility (Settings › Chats, or the chat's own): photos
      // and videos people send go to the gallery as they come (WhatsApp's).
      peerMessage: (channelId, chat) {
        final cache = AssetCache.instance;
        if (cache != null) unawaited(showInGallery(cache, channelId, chat));
      },
      // §28: lost messages of our own come back from the other phone.
      askOwnMessages: (channelId, peer, since, upTo) => unawaited(chatService
          .askOwnMessages(channelId, peer, since, upTo)
          .catchError((Object _) {})),
      resendOwnMessages: (requester, channelId, since, upTo) => unawaited(
          chatService
              .resendOwnMessages(requester, channelId, since, upTo)
              .catchError((Object _) {})),
      dmReadReceipts: () => chatService.readReceipts.value,
      // Decision 285: someone in the address book just joined. A push
      // wake only forgets the misses; the app's next start looks up.
      contactJoined: adoptGroups
          ? (_) => unawaited(
              syncDeviceContacts(chatService).catchError((Object _) {}))
          : null,
      core: _core?.then((core) => core.ask),
      server: authClient.ask,
      queued: scheduler?.tickSoon,
    );
    await next.start();
    inboundReceiver = next;
    // A push wake has seconds to deliver; the foreground app catches up.
    if (adoptGroups) unawaited(mirrorServer());
    // A group invite just accepted: built like any group we were added to.
    chatService.adoptGroup = (channelId, json) =>
        next.adoptGroups({channelId: groupRosterFromJson(json)});
    chatService.bindTypingSource(next.typingEvents);
    chatService.bindDeliverySource(next.peerMessagesStored);
    // Every inbound message, WS or pull, lands here: off screen it
    // notifies (the WS stays up while the app is in the background).
    notifications.bindSource(next.peerMessagesStored);
  }
}

/// Where a fresh account database's pull pointer starts (an existing
/// one keeps its own, so a re-login still gets what came while signed
/// out): the sign-in, in server time — the otp/verify `Date`, less a
/// minute for its one-second precision — so a new install does not
/// replay the 30 days the server keeps. No `Date`: 0, all of it.
/// Revisit with end-to-end encryption.
int freshSyncPointer(DateTime? signedInAt) =>
    signedInAt == null ? 0 : signedInAt.millisecondsSinceEpoch - 60000;

/// Fires each time the phone's traffic moves to another network: Wi-Fi to
/// mobile data, back from none. Not for the first report (where it
/// already is), nor for a VPN or Bluetooth coming and going beside it.
/// One Wi-Fi to another reads as no change: [WsTransport.checkAlive] has it.
Stream<void> networkSwitches(Stream<List<ConnectivityResult>> reports) {
  Set<ConnectivityResult>? last;
  return reports.where((report) {
    final now = report.toSet()
      ..removeAll(const [ConnectivityResult.vpn, ConnectivityResult.bluetooth]);
    if (now.isEmpty) return false;
    final before = last;
    last = now;
    return before != null &&
        !setEquals(before, now) &&
        !now.contains(ConnectivityResult.none);
  });
}

/// SYNC_PROTOCOL §10.6 pull loop. Pull a page of what the server holds
/// for us from the account's pointer on ([InboundReceiver.syncPointer],
/// inclusive), feed each frame into the same fanout stream as live
/// WS_PUSHes, wait for [receiver] to apply them, and if it handled them
/// all move the pointer to the page's newest stamp and pull again while
/// the server says there is `more`; then release the WS post-connect
/// buffer (live frames captured during the window flush in arrival
/// order). Safe to call many times — [InboundReceiver] dedups by op_id;
/// [WsTransport.endSyncBuffer] is idempotent. Returns how many frames
/// the server handed over; [onUnanswered] when it did not answer.
Future<int> pullPendingPages(
  RestTransport rest,
  WsTransport ws,
  InboundReceiver? receiver, {
  void Function()? onUnanswered,
}) async {
  var pulled = 0;
  // A socket that comes up meanwhile has its own pull to wait for: this
  // one may have asked before what it must bring was there.
  final connected = ws.currentState == TransportState.connected;
  try {
    if (receiver == null) return 0;
    // Live frames stop moving the pointer while this runs: until it
    // has every page, they may be newer than what it has yet to bring.
    final token = receiver.holdSyncPointer();
    final from = receiver.syncPointer;
    while (true) {
      final since = receiver.syncPointer;
      final asked = Stopwatch()..start();
      final page = await rest.pullPendingSync(since: since);
      debugPrint('Sync: ${page == null ? 'no answer' : 'answered'} after '
          '${asked.elapsedMilliseconds} ms');
      if (page == null) {
        onUnanswered?.call();
        break;
      }
      pulled += page.envelopes.length;
      final ids = {for (final env in page.envelopes) env.opId}..remove('');
      final handled = <String>{};
      final sub = receiver.handled.listen((id) {
        if (ids.contains(id)) handled.add(id);
      });
      for (final env in page.envelopes) {
        ws.injectPush(env);
      }
      await receiver.drainPending();
      await sub.cancel();
      // A frame that failed keeps the pointer before it, so the next
      // pull from there brings it back.
      final all = handled.length == ids.length;
      if (all) {
        final newest = page.envelopes.isEmpty
            ? since
            : page.envelopes.last.serverTimestampMs;
        await receiver.advanceSyncPointer(newest,
            release: page.more || page.again ? null : token);
      }
      // Asked for before the app was up: a socket that came up since holds
      // back what came after that, for this to bring.
      if (page.again) continue;
      if (!all) break;
      // Never spin on a page that moved nothing. ponytail: more than a
      // page of frames in one millisecond stalls here; that needs an
      // op_id tie-break in the cursor.
      if (!page.more || receiver.syncPointer <= since) break;
    }
    debugPrint('Sync: pulled $pulled frames, pointer $from -> '
        '${receiver.syncPointer}');
  } finally {
    if (connected) ws.endSyncBuffer();
  }
  return pulled;
}

/// [background]: the engine a distributor starts to deliver a wake.
/// [pushEvents]: false for a WorkManager job, which pulls on its own and
/// must not take the push plugin's inbox: the plugin hands it to whichever
/// engine initialized last, and WorkManager destroys a job's engine when
/// the job ends, so every wake after it would be lost (PushInbox.kt).
Future<AppServices> initializeApp({
  bool background = false,
  bool pushEvents = true,
  @visibleForTesting Uri? server,
}) async {
  final steps = _StartSteps();
  final apiUrl = server ?? Uri.parse(ConfigStore.apiUrl);
  // First thing in a push wake: the double tick waits for its fetch.
  final early = background && pushEvents ? connectingClient(apiUrl) : null;
  await configStore.init();
  final info = configStore.packageInfo;
  await CrashReports.install(build: '${info.version}+${info.buildNumber}');
  await TesterLog.install(
      engine: background ? (pushEvents ? 'wake' : 'bg') : 'app',
      build: '${info.version}+${info.buildNumber}');

  steps.done('info');

  // --- config / secure-storage bootstrapping --------------------------------
  final prefs = await SharedPreferences.getInstance();
  await archiveV2Data();
  final consentAccepted =
      (prefs.getBool(kV3ConsentAcceptedKey) ?? false) || !await hasV2Data();
  VartalapTheme.themeMode = switch (prefs.getString('theme_mode')) {
    'light' => ThemeMode.light,
    'dark' => ThemeMode.dark,
    _ => ThemeMode.system,
  };

  // --- local store: one file per account, opened once we know who ---------
  final docsDir = await getApplicationDocumentsDirectory();
  steps.done('files');

  // --- transport + auth -----------------------------------------------------
  final wsUrl = server?.replace(scheme: 'ws', path: '/wss') ??
      Uri.parse(ConfigStore.wsUrl);

  // Every call to our server says which build this is (decision 192).
  final httpClient = AppBuildClient(configStore.appBuild, apiUrl.host, early);
  final repeating = repeatingClient(httpClient);
  final authClient = AuthClient(baseUrl: apiUrl, httpClient: httpClient);
  final authService = AuthService(client: authClient);
  await authService.init(
      hasAccountDatabase: (userId) =>
          File(accountDbPath(docsDir.path, userId)).exists());
  steps.done('session');

  final wsTransport = WsTransport(
      endpoint: wsUrl, auth: authClient, appBuild: configStore.appBuild);
  // `connectivity_plus` is Flutter-only, so the pure-Dart transport
  // package takes a plain `Stream<bool>` instead of depending on it
  // directly — mapped here from "no connectivity path at all" to the
  // scheduler-visible connected/disconnected state (§4.7 plumbing).
  final restTransport = RestTransport(
    baseUrl: apiUrl,
    auth: authClient,
    httpClient: repeating,
    connectivityStream: Connectivity()
        .onConnectivityChanged
        .map((results) => !results.contains(ConnectivityResult.none)),
  );

  // Start the WS transport. If no accesskey yet (pre-login), it stays
  // disconnected and auto-connects once auth lands. Reconnect with
  // backoff on disconnect. Never in a wake's background engine: it only
  // pulls and notifies, and its socket would outlive the wake and fight
  // the app's own for this device (the server keeps one per device),
  // each replacing the other about once a second.
  TesterLog.instance?.watch(wsTransport, restTransport);
  // Not waited for: the first screen came only once this connect was
  // over, up to 20 s on a network that drops packets.
  if (!background) {
    unawaited(wsTransport.start());
    networkSwitches(Connectivity().onConnectivityChanged)
        .listen((_) => unawaited(wsTransport.networkChanged()));
    // Every report, also one of the same kind, which `Connectivity()`
    // leaves out: one Wi-Fi to another is only that.
    ConnectivityPlatform.instance.onConnectivityChanged.listen((report) {
      TesterLog.instance
          ?.add('network', 'report: ${report.map((r) => r.name).join(', ')}');
      wsTransport.checkAlive();
    });
  }
  try {
    await Workmanager().initialize(backgroundJob);
  } catch (e) {
    debugPrint('WorkManager init failed: $e');
  }

  // The account's store comes and goes with sign-in ([AppServices.store]).
  late final AppServices services;
  final notifications = MessageNotifications(
    store: () => services.store,
    selfUserId: () => authClient.currentUserId,
    onAction: notificationAction,
  );
  await notifications.init();
  steps.done('plugins');

  // What a wake sends, the receipts for what it pulled first: the wake is
  // not done before that is out.
  Future<void> wakeSends = Future.value();
  final pushService = PushService(
    authClient: authClient,
    notifyWake: (pulled) async {
      await notifications.afterWake(pulled);
      await wakeSends;
    },
  );

  services = AppServices(
    authClient: authClient,
    authService: authService,
    wsTransport: wsTransport,
    restTransport: restTransport,
    opTransport: background
        ? OpsTransport(
            wsEndpoint: wsUrl, auth: authClient, httpClient: repeating)
        : null,
    pushService: pushService,
    notifications: notifications,
    consentAccepted: consentAccepted,
    pushPromptSeen: prefs.getBool(kPushPromptSeenKey) ?? false,
    dbDir: docsDir.path,
  );
  // The store, scheduler and chat service are the account's: built at
  // login, closed (file kept) at logout.
  authService.onLogin = services.openAccount;
  authService.onLogout = services.closeAccount;

  // SYNC_PROTOCOL §12.3 — the wake says nothing, so the client owns
  // the follow-up: the app's WS back up, then pull from the pointer. A
  // cold wake calls in before the account below is open: without the
  // wait its pull has no receiver, finds nothing and says "New activity",
  // and the real pull lands after Android has frozen the app.
  final accountOpened = Completer<void>();
  pushService.onWake = () async {
    unawaited(logWake());
    // alongside, not first: the pull has 5 s before its notification
    if (!background) {
      unawaited(wsTransport.start());
      // Up since before Android froze us, it may be dead and not show it:
      // the receipts would sit on it for [WsTransport.ackSilence].
      wsTransport.checkAlive();
    }
    await accountOpened.future;
    final pulled = await services.pullPendingSync();
    // The delivery receipts for what came, and anything else queued,
    // without holding up the notifications. A wake's own engine has no
    // socket: there they go over https.
    wakeSends = services.sendQueued();
    return pulled;
  };
  // AUTH_CONTRACT §5.1 — deregister while the accesskey still works.
  authService.onBeforeLogout = () async {
    await forbidNativeWake(services.store);
    await notifications.cancelAll();
    await pushService.deregister();
    // the message check and any queued send were this account's
    await Workmanager().cancelAll().catchError((Object _) {});
  };
  try {
    if (pushEvents) {
      final started = pushService.start(reconcile: !background);
      // The app's first screen does not wait for it: registering asks
      // Google or our server.
      if (background) {
        await started;
      } else {
        unawaited(started.catchError(
            (Object e) => debugPrint('Push init failed: $e')));
      }
    }
  } catch (e) {
    // No distributor plugin (desktop, tests) — push is simply off.
    debugPrint('Push init failed: $e');
  }
  if (!background) {
    onNativeWake(
      stored: () => services.store?.notifyChanged(const {
        'channels', 'channel_members', 'contacts', 'invites', //
        'messages', 'reactions', 'event_rsvps', 'outbound_ops',
      }),
      act: (action, channelId, input) {
        if (services.store == null) return false;
        // not waited for: it has been taken
        unawaited(services.notifications.act(services.chatService,
            action: action, channelId: channelId, input: input));
        return true;
      },
    );
    handleLiveLocationCalls();
    unawaited(refreshBackgroundAccess());
    // Decision 201: the message check keeps pace with push.
    void poll() {
      final state = pushService.state.value;
      if (state == PushState.unknown || authClient.currentUserId == null) {
        return;
      }
      unawaited(
          services.schedulePoll(pushWorks: state == PushState.registered));
    }

    pushService.state.addListener(poll);
    poll();
  }

  // If we already have a signed-in session (restoreSession populated
  // currentUserId), open its store and stand up the inbound receiver now
  // so push frames apply from first WS connection. Otherwise it lands on
  // login. A wake with no one signed in leaves the disk alone.
  steps.done('push');
  final restoredUserId = authClient.currentUserId;
  if (restoredUserId != null || !background) {
    await migrateLegacyDb(docsDir.path, restoredUserId);
  }
  try {
    if (restoredUserId != null) {
      await services.openAccount(restoredUserId, adoptGroups: !background);
      steps.done('account');
      TesterLog.instance?.add('start', 'account opened $steps');
      // Shares still running get their service back (a restart, or
      // Android stopped it).
      if (!background) {
        unawaited(LiveLocation.instance?.resume().catchError(
            // signed out meanwhile; the next start looks again
            (Object e) => debugPrint('Live location not resumed: $e')));
      }
      // Decision 208: new joiners in the address book show on start.
      if (!background && authService.username != null) {
        unawaited(syncDeviceContacts(services.chatService)
            .catchError((Object _) {}));
      }
      // Decisions 296, 297: the device's attestation JWT, made or renewed
      // on every start (phones signed in before attestation included);
      // never a sign-out.
      if (!background && authService.username != null) {
        unawaited(authService.attestOnLaunch().catchError((Object _) {}));
      }
    }
  } catch (e) {
    // A job fails and WorkManager tries it again; the app opens all the
    // same and says why ([AppServices.openFailed]).
    if (background) rethrow;
    debugPrint('Account not opened: $e');
  } finally {
    accountOpened.complete();
  }

  return services;
}

/// The 9-hex user_id lives in `AuthClient.currentUserId` after
/// restoreSession or OTP verify.
int _parseUserIdOrZero(String userId) {
  try {
    return Uuid7Gen.parseUserIdHex(userId);
  } catch (_) {
    // Corrupt stored user_id — log and proceed with 0. On the next
    // OTP verify the fresh user_id replaces this and the account is
    // reopened with it.
    return 0;
  }
}

/// [InboundReceiver.resolveProfile] callback — the one place the sync
/// package's decision-79 stranger-DM backfill reaches into
/// `vartalap_transport` (the receiver itself must stay transport-free).
/// Errors propagate to the receiver's own best-effort catch.
Future<ContactProfile?> _resolveContactProfile(
  AuthClient client,
  String userId,
) async {
  final json = await client.getUser(userId);
  return ContactProfile(
    username: json['username'] as String?,
    displayName: json['displayName'] as String?,
    avatarUrl: json['avatarUrl'] as String?,
  );
}

/// §15.6 — groups the server has for us that this device doesn't (a
/// reinstall, or an add whose event was lost). Best-effort: offline,
/// the next login tries again.
/// Their ids, or null when the server could not be asked.
Future<Set<String>?> _adoptServerGroups(
  AuthClient client,
  InboundReceiver? receiver,
) async {
  try {
    final groups = await client.getChannels();
    await receiver?.adoptGroups({
      for (final g in groups) g['channel_id'] as String: groupRosterFromJson(g),
    });
    return {for (final g in groups) g['channel_id'] as String};
  } catch (e) {
    // ignore: avoid_print
    print('adoptServerGroups failed: $e');
    return null;
  }
}

/// Root widget. Subscribes to [AuthService.authStateChange] and swaps
/// the home widget without tearing down the service graph underneath.
class App extends StatefulWidget {
  final AppServices services;
  const App({super.key, required this.services});

  @override
  State<App> createState() => _AppState();
}

class _AppState extends State<App> with WidgetsBindingObserver {
  late bool _isLogin;
  late bool _consentAccepted;
  late bool _pushPromptSeen;
  /// AUTH_CONTRACT §2.4 — null means the mandatory "choose username"
  /// step is still outstanding, for a fresh signup AND for a restored
  /// session whose stored profile has no handle.
  String? _username;

  /// Decision 223: the username was just picked, so "who can find you by
  /// your number" comes next. In memory only: an app killed on that step
  /// keeps the default, changeable in Settings › Privacy.
  bool _askDiscoverability = false;
  late StreamSubscription<bool> _authSub;
  late StreamSubscription<String?> _usernameSub;
  StreamSubscription<TransportState>? _wsStateSub;
  StreamSubscription<void>? _authFailureSub;
  StreamSubscription<void>? _reauthRequiredSub;
  // Held so the auth-state listener can pop the navigator back to the
  // root before [_home] swaps in the login flow. Without this, screens
  // pushed on top of the chat list (Profile, Settings, …) survive the
  // logout and the user has to back out of them manually.
  final GlobalKey<NavigatorState> _navKey = GlobalKey<NavigatorState>();
  final _messenger = GlobalKey<ScaffoldMessengerState>();

  /// A "Report" snack bar is up: one at a time, however many errors.
  bool _reportOffered = false;

  /// A `vartalap://u/` profile link (decision 152) waiting for a signed
  /// in user with a handle: opened from the camera, a browser or chat.
  String? _pendingLink;

  /// The chat a tapped notification asked for, waiting like
  /// [_pendingLink] for a signed in user with a handle.
  String? _pendingChat;

  /// What another app shared, waiting like [_pendingChat], and for an
  /// unlocked account (behind the update gate there is no navigator).
  SharedItems? _pendingShare;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _markOnScreen(true);
    IsolateNameServer.removePortNameMapping(_actionPort);
    IsolateNameServer.registerPortWithName(_actions.sendPort, _actionPort);
    _actions.listen(_onNotificationAction);
    CrashReports.instance?.onRecorded = _offerReport;
    // Cold start: Flutter hands the link over as the initial route.
    final initial = WidgetsBinding.instance.platformDispatcher.defaultRouteName;
    if (parseUsernameLink(initial) != null) _pendingLink = initial;
    _consentAccepted = widget.services.consentAccepted;
    _pushPromptSeen = widget.services.pushPromptSeen;
    // A chat's notification opens that chat; "New activity" and the
    // summary name none, so they surface the chat list (the root route).
    final notifications = widget.services.notifications;
    notifications.onTap = (channelId) {
      if (channelId == null) {
        _navKey.currentState?.popUntil((route) => route.isFirst);
      } else {
        setState(() => _pendingChat = channelId);
      }
    };
    // Cold start: the plugin keeps the tap that launched us.
    unawaited(notifications.launchChannel().then((channelId) {
      if (channelId != null && mounted) {
        setState(() => _pendingChat = channelId);
      }
    }));
    unawaited(notifications.cancelWake());
    listenForShares((share) {
      if (!mounted) {
        unawaited(share.discard());
        return;
      }
      // the newest share wins, as on any phone
      unawaited(_pendingShare?.discard());
      setState(() => _pendingShare = share);
    });
    _isLogin = widget.services.authService.isLoggedIn;
    widget.services.cryptoLocked.addListener(_onCryptoLocked);
    widget.services.openFailed.addListener(_onCryptoLocked);
    _username = widget.services.authService.username;
    _usernameSub = widget.services.authService.usernameChange.listen((u) {
      setState(() => _username = u);
      // AUTH_CONTRACT §2.4: push/vapid and push/topic are behind the
      // USERNAME_REQUIRED gate like every other authenticated route, so
      // the endpoint can only be registered once the handle lands.
      // Signing in to an account that has one says so before the account
      // is open: authStateChange below has that one.
      if (u != null && widget.services.store != null) {
        unawaited(widget.services.publishKeys());
        unawaited(widget.services.mirrorServer(ifMissing: true));
        _onSignedIn();
      }
    });
    _authSub = widget.services.authService.authStateChange.listen((loggedIn) {
      if (!loggedIn) {
        // Tear down any pushed routes (Profile, Settings, Chat, …) so
        // the login screen replaces the *whole* surface, not just the
        // root underneath an existing stack.
        _navKey.currentState?.popUntil((route) => route.isFirst);
      }
      if (loggedIn) {
        final userId = widget.services.authService.currentUserId;
        if (userId != null) {
          // AuthService.onLogin already opened the account (store,
          // scheduler, receiver bound to this user_id), so pull
          // whatever the server has queued.
          unawaited(widget.services.pullPendingSync());
          // Kick the WS transport so it connects now that we have an
          // accesskey. If already connected this is a no-op.
          unawaited(widget.services.wsTransport.start());
          // AUTH_CONTRACT §5.1: the endpoint is stored per (user, device),
          // so a new session must re-post the endpoint it holds — once
          // the §2.4 username gate is open (the usernameChange listener
          // above covers the signup case).
          if (widget.services.authService.username != null) _onSignedIn();
        }
      }
      setState(() => _isLogin = loggedIn);
    });
    // Re-pull on every WS reconnect so frames queued while offline
    // arrive without waiting for an app restart. Server never pushes
    // on connect; the client owns the trigger.
    _wsStateSub = widget.services.wsTransport.state.listen((s) {
      if (s == TransportState.connected) {
        unawaited(widget.services.pullPendingSync());
        unawaited(widget.services.mirrorServer(ifMissing: true));
      }
    });
    // And once now: the socket may have come up before this listened, its
    // frames held until a pull; with no socket, https still brings what
    // the server queued.
    unawaited(widget.services.pullPendingSync());

    // Refresh accesskey on AUTH_FAILURE / WS_REAUTH_REQUIRED. Both
    // streams just say "something failed auth" — AuthService coalesces
    // concurrent attempts so two near-simultaneous signals only hit
    // the server once. On success, unpause the scheduler; on failure
    // AuthService logs out, which fires authStateChange=false above.
    _authFailureSub = widget.services.authFailures.listen((_) {
      _refreshAuthOnDemand();
    });
    _reauthRequiredSub =
        widget.services.wsTransport.reauthRequired.listen((_) {
      _refreshAuthOnDemand();
    });
  }

  /// Signed in, with a username: what waits for both.
  void _onSignedIn() {
    final services = widget.services;
    unawaited(services.pushService.refresh());
    unawaited(
        services.authService.attestOnLaunch().catchError((Object _) {}));
    // No store: its encryption is locked ([CryptoLockedScreen]).
    if (services.store != null) {
      unawaited(syncDeviceContacts(services.chatService)
          .catchError((Object _) {}));
    }
  }

  /// The app was running: the link comes as a pushed route. Ours, so
  /// the navigator never tries it as a page name.
  @override
  Future<bool> didPushRouteInformation(RouteInformation info) async {
    final link = info.uri.toString();
    if (parseUsernameLink(link) == null) return false;
    setState(() => _pendingLink = link);
    return true;
  }

  /// Signed in, with a username, and its database open: what a link, a
  /// notification's chat or a share waits for.
  bool get _accountOpen =>
      _isLogin &&
      _username != null &&
      widget.services.cryptoLocked.value == null &&
      widget.services.openFailed.value == null;

  void _openPendingLink() {
    final link = _pendingLink;
    final context = _navKey.currentContext;
    if (link == null || context == null || !_accountOpen) return;
    _pendingLink = null;
    unawaited(openUsernameLink(
      context,
      link: link,
      chatService: widget.services.chatService,
      authService: widget.services.authService,
    ));
  }

  Future<void> _openPendingChat() async {
    final channelId = _pendingChat;
    if (channelId == null || !_accountOpen) return;
    _pendingChat = null;
    if (channelId == kInvitesNotification) {
      final navigator = _navKey.currentState;
      navigator?.popUntil((route) => route.isFirst);
      unawaited(navigator?.push(MaterialPageRoute<void>(
        builder: (_) => InvitesScreen(
          chatService: widget.services.chatService,
          authService: widget.services.authService,
        ),
      )));
      return;
    }
    final chat = await widget.services.chatService.fetchChannel(channelId);
    final navigator = _navKey.currentState;
    if (chat == null || navigator == null) return;
    navigator.popUntil((route) => route.isFirst);
    unawaited(navigator.push(MaterialPageRoute<void>(
      builder: (_) => ChatScreen(
        channelId: chat.channelId,
        channelName: chat.title,
        channelKind: chat.kind,
        chatService: widget.services.chatService,
        authService: widget.services.authService,
      ),
    )));
  }

  void _openPendingShare() {
    final share = _pendingShare;
    final navigator = _navKey.currentState;
    if (share == null ||
        navigator == null ||
        !_accountOpen ||
        _askDiscoverability) {
      return;
    }
    _pendingShare = null;
    unawaited(sendShared(
      navigator,
      share,
      chatService: widget.services.chatService,
      authService: widget.services.authService,
    ));
  }

  /// Back on screen: the generic "New activity" has said its piece.
  final _onScreen = ReceivePort();

  /// [notificationAction] hands a notification's button over here.
  final _actions = ReceivePort();

  Future<void> _onNotificationAction(dynamic message) async {
    final [action, channelId, input, SendPort taken] = message as List;
    taken.send(true);
    final services = widget.services;
    if (services.store == null) return;
    await services.notifications.act(services.chatService,
        action: action as String?,
        channelId: channelId as String?,
        input: input as String?);
    // Off screen the socket may be down or Android may freeze us: what
    // is left goes as when the app is left with something unsent.
    if (await services.store?.hasUnsentOps() ?? false) {
      await services.scheduleSend(delay: const Duration(seconds: 15));
    }
  }

  void _markOnScreen(bool onScreen) {
    IsolateNameServer.removePortNameMapping(_onScreenPort);
    if (onScreen) {
      IsolateNameServer.registerPortWithName(
          _onScreen.sendPort, _onScreenPort);
    }
  }

  /// Chat notifications stay until their chat is read.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final services = widget.services;
    // Still on screen while inactive (the shade pulled down, Recents).
    final onScreen = state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
    _markOnScreen(onScreen);
    // last seen and online (SYNC_PROTOCOL §22) follow the same screen
    if (services.store != null) services.chatService.setOnScreen(onScreen);
    if (state == AppLifecycleState.resumed) {
      // the user may have changed it in Settings meanwhile
      unawaited(refreshBackgroundAccess());
      unawaited(services.notifications.cancelWake());
      services.backUpSoon();
      // not after the backoff the background's cut network built up
      unawaited(services.wsTransport.retryNow());
      // what came meanwhile need not wait for the socket
      if (services.wsTransport.currentState != TransportState.connected) {
        unawaited(services.pullPendingSync());
      }
      // the socket sends again
      unawaited(Workmanager()
          .cancelByUniqueName(AppServices._sendJob)
          .catchError((Object _) {}));
    } else {
      // Leaving with something unsent: it goes once there is network,
      // whether or not the app is still alive by then. Not only on
      // `paused`: swiped away from Recents, the app only got `inactive`.
      unawaited(() async {
        if (await services.store?.hasUnsentOps() ?? false) {
          await services.scheduleSend(delay: const Duration(seconds: 15));
        }
      }());
    }
  }

  Future<void> _refreshAuthOnDemand() async {
    if (!widget.services.authService.isLoggedIn) return;
    final ok = await widget.services.authService.refreshSession();
    if (ok && mounted) {
      widget.services.scheduler?.resumeAfterAuthRefresh();
      // refused for its old key: not after the backoff
      unawaited(widget.services.wsTransport.retryNow());
    }
  }

  void _onCryptoLocked() => setState(() {});

  void _onConsentAccepted() {
    setState(() => _consentAccepted = true);
  }

  Widget _home() {
    if (!_consentAccepted) {
      return DestructiveResetConsentScreen(onAccepted: _onConsentAccepted);
    }
    if (!_isLogin) {
      return IntroductionScreen(authService: widget.services.authService);
    }
    if (widget.services.cryptoLocked.value != null) {
      return CryptoLockedScreen(
        onRetry: widget.services.retryAccount,
        onReset: widget.services.resetCrypto,
      );
    }
    if (widget.services.openFailed.value case final failure?) {
      return CryptoLockedScreen(
          onRetry: widget.services.retryAccount, failure: failure);
    }
    if (_username == null) {
      // A new account has no backup to bring back.
      widget.services.offerRestore = false;
      // §2.4: not a route the user can pop out of — every other
      // authenticated route is 403 USERNAME_REQUIRED until this lands.
      return ChooseUsernameScreen(
        authService: widget.services.authService,
        onDone: () => setState(() => _askDiscoverability = true),
      );
    }
    if (_askDiscoverability) {
      return DiscoverabilityScreen(
        authService: widget.services.authService,
        onDone: () => setState(() => _askDiscoverability = false),
      );
    }
    if (widget.services.backup case final backup?
        when widget.services.offerRestore) {
      return RestoreOfferScreen(
        backup: backup,
        onDone: () => setState(() => widget.services.offerRestore = false),
      );
    }
    final chats = HomeScreen(
      chatService: widget.services.chatService,
      authService: widget.services.authService,
      config: configStore,
    );
    if (_pushPromptSeen) return chats;
    // Decision 6 first-run onboarding: the push chooser, shown after the
    // username step and only while there is a question to ask (Google
    // on offer, or no single push app to use silently).
    return ValueListenableBuilder<PushState>(
      valueListenable: widget.services.pushService.state,
      builder: (context, pushState, child) =>
          pushState == PushState.choiceNeeded
              ? PushOnboardingScreen(
                  push: widget.services.pushService,
                  onDone: _onPushPromptDone,
                )
              : child!,
      child: chats,
    );
  }

  Future<void> _onPushPromptDone() async {
    setState(() => _pushPromptSeen = true);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(kPushPromptSeenKey, true);
  }

  @override
  Widget build(BuildContext context) {
    if (_pendingLink != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _openPendingLink());
    }
    if (_pendingChat != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _openPendingChat());
    }
    if (_pendingShare != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _openPendingShare());
    }
    return AppServicesProvider(
        services: widget.services,
        child: ValueListenableBuilder<ThemeMode>(
          valueListenable: VartalapTheme.themeModeNotifier,
          builder: (context, themeMode, _) => MaterialApp(
            title: configStore.packageInfo.appName,
            debugShowCheckedModeBanner: kDebugMode,
            themeMode: themeMode,
            theme: VartalapTheme.light.data,
            darkTheme: VartalapTheme.dark.data,
            navigatorKey: _navKey,
            scaffoldMessengerKey: _messenger,
            navigatorObservers: [chatRouteObserver],
            builder: (context, child) => _SystemBars(
                child: AppUpdateGate(
                    appBuild: configStore.appBuild, child: child!)),
            // Home, always (this is home's route, rebuilt with the app's
            // state): a cold-start profile link is the platform's initial
            // route, but it is opened over home, not as a page.
            onGenerateInitialRoutes: (_) => [
              MaterialPageRoute<void>(
                settings: const RouteSettings(name: '/'),
                builder: (_) => _home(),
              ),
            ],
            onGenerateRoute: (settings) {
            // No named routes in v3.0 — screens push each other
            // through direct constructor calls so dependencies are
            // explicit. Intent deep-links and push-notification
            // deep-links re-land in step 11 on their own route table.
            if (settings.name == '/chats') {
              return MaterialPageRoute(
                builder: (_) => ChatsScreen(
                  chatService: widget.services.chatService,
                  authService: widget.services.authService,
                  config: configStore,
                ),
              );
            }
            if (settings.name?.startsWith('/chat/') ?? false) {
              final channelId = settings.name!.substring('/chat/'.length);
              return MaterialPageRoute(
                builder: (_) => ChatScreen(
                  channelId: channelId,
                  channelName: channelId,
                  // Deep-link route doesn't know the kind yet — step 11
                  // will resolve it from the store before constructing
                  // the route. Defaulting to 'one_to_one' (SYNC_PROTOCOL
                  // §11.3) is wrong for groups (they'd lose the Leave
                  // option) but matches the v3.0 deep-link surface,
                  // which only fires for DMs.
                  channelKind: 'one_to_one',
                  chatService: widget.services.chatService,
                  authService: widget.services.authService,
                ),
              );
            }
            return null;
          },
          ),
        ),
      );
  }

  /// An error was just kept: offer to send it now rather than at the next
  /// start (decision 269). Report opens the usual dialog; ignored, it
  /// waits for the next start as before.
  void _offerReport() {
    final messenger = _messenger.currentState;
    if (_reportOffered || messenger == null) return;
    _reportOffered = true;
    messenger
        .showSnackBar(SnackBar(
          content: const Text('Vartalap ran into a problem'),
          duration: const Duration(seconds: 8),
          persist: false,
          action: SnackBarAction(
            label: 'Report',
            onPressed: () {
              final context = _navKey.currentContext;
              if (context != null) CrashReports.instance?.offer(context);
            },
          ),
        ))
        .closed
        .then((_) => _reportOffered = false);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (CrashReports.instance?.onRecorded == _offerReport) {
      CrashReports.instance?.onRecorded = null;
    }
    _markOnScreen(false);
    _onScreen.close();
    IsolateNameServer.removePortNameMapping(_actionPort);
    _actions.close();
    widget.services.cryptoLocked.removeListener(_onCryptoLocked);
    widget.services.openFailed.removeListener(_onCryptoLocked);
    _authSub.cancel();
    _usernameSub.cancel();
    _wsStateSub?.cancel();
    _authFailureSub?.cancel();
    _reauthRequiredSub?.cancel();
    widget.services.pushService.dispose();
    unawaited(widget.services.closeAccount());
    unawaited(widget.services.authService.dispose());
    super.dispose();
  }
}

/// The system nav bar follows the app's theme, not the phone's: the
/// window behind Flutter takes the theme's surface (Android 15+ tints
/// the bar from it) and the bar's icons flip with it. App bars only
/// reach the status bar, so this region is what sits at the bottom.
class _SystemBars extends StatelessWidget {
  final Widget child;
  const _SystemBars({required this.child});

  static int? _window;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final surface = theme.colorScheme.surface.toARGB32();
    if (_window != surface) {
      _window = surface;
      const MethodChannel('vartalap/window')
          .invokeMethod<void>('setBackground', surface)
          .catchError((Object _) {}); // widget tests have no platform
    }
    final dark = theme.brightness == Brightness.dark;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: (dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark)
          .copyWith(systemNavigationBarColor: theme.colorScheme.surface),
      child: child,
    );
  }
}
