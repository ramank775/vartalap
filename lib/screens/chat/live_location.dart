/// Live location's screens (SYNC_PROTOCOL §21): the attach menu's
/// Location screen, how long to share, and the view a bubble opens. The
/// bubble is [LiveLocationCard], with the other cards in rich_messages.dart.
///
/// Maps are OpenStreetMap's (location_map.dart); "Open in Maps" offers
/// every maps app the phone has, in Android's chooser (a `geo:` link).
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart' show CameraFit, MapController;
import 'package:latlong2/latlong.dart' show LatLng;
import 'package:permission_handler/permission_handler.dart';
import 'package:vartalap/screens/chat/rich_messages.dart';
import 'package:vartalap/services/live_location.dart';
import 'package:vartalap/theme/theme.dart';
import 'package:vartalap/utils/rich_message.dart';
import 'package:vartalap/widgets/avator.dart';
import 'package:vartalap/widgets/location_map.dart';

String _time(BuildContext context, int ms) =>
    TimeOfDay.fromDateTime(DateTime.fromMillisecondsSinceEpoch(ms))
        .format(context);

/// "Live until 10:42", or that it ended.
String liveUntilLabel(BuildContext context, LiveShare share, int nowMs) =>
    share.liveAt(nowMs)
        ? 'Live until ${_time(context, share.untilMs)}'
        : 'Live location ended';

/// How fresh the position is: "Updated just now", "Updated 2 min ago",
/// "Updated at 10:05".
String liveUpdatedLabel(BuildContext context, int? atMs, int nowMs) {
  if (atMs == null) return 'Waiting for the first position';
  final minutes = math.max(0, nowMs - atMs) ~/ 60000;
  if (minutes < 1) return 'Updated just now';
  if (minutes < 60) return 'Updated $minutes min ago';
  return 'Updated at ${_time(context, atMs)}';
}

String liveDurationLabel(Duration d) => d.inMinutes < 60
    ? '${d.inMinutes} minutes'
    : '${d.inHours} ${d.inHours == 1 ? 'hour' : 'hours'}';

void _toast(BuildContext context, String text) => ScaffoldMessenger.of(context)
  ..hideCurrentSnackBar()
  ..showSnackBar(SnackBar(content: Text(text)));

/// The attach menu's Location ([SendLocationScreen]): live (for a while)
/// or where you are now ([sendCurrent], the one-shot location message),
/// and, given [onRequest], Request location.
Future<void> showLocationSheet(
  BuildContext context, {
  required String channelId,
  required Future<void> Function(GeoPoint point) sendCurrent,
  Future<void> Function()? onRequest,
}) async {
  final choice = await Navigator.of(context).push<Object>(MaterialPageRoute(
      builder: (_) => SendLocationScreen(canRequest: onRequest != null)));
  if (choice == null || !context.mounted) return;
  if (choice is GeoPoint) return sendCurrent(choice);
  if (choice == SendLocationScreen.kRequest) return onRequest!();
  await shareLiveFor(context, channelId);
}

/// Share live location's how long, then the share.
Future<void> shareLiveFor(BuildContext context, String channelId) async {
  final duration =
      await pickLiveDuration(context, title: 'Share live location for');
  if (duration == null || !context.mounted) return;
  await shareLiveLocation(context, channelId, duration);
}

/// Request location (SYNC_PROTOCOL §21.6): [send] the request for where
/// they are now or live. A contact who lets us turn their live location
/// on ([LiveLocation.allowedBy], 1:1 only) is offered that too, as in
/// chat info.
Future<void> askForLocation(
  BuildContext context, {
  required Future<void> Function(bool live) send,
  String? peerUserId,
  String peerName = '',
}) async {
  final live = LiveLocation.instance;
  final canTurnOn =
      peerUserId != null && live != null && await live.allowedBy(peerUserId);
  if (!context.mounted) return;
  final choice = await showModalBottomSheet<String>(
    context: context,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
                kSpaceMd, kSpaceMd, kSpaceMd, kSpaceSm),
            child: Text('Ask for their location',
                style: Theme.of(ctx).textTheme.titleMedium),
          ),
          ListTile(
            leading: const Icon(Icons.my_location),
            title: const Text('Current location'),
            subtitle: const Text('Where they are now'),
            onTap: () => Navigator.of(ctx).pop('now'),
          ),
          ListTile(
            leading: const Icon(Icons.share_location),
            title: const Text('Live location'),
            subtitle: const Text('Where they are, for as long as they '
                'choose'),
            onTap: () => Navigator.of(ctx).pop('live'),
          ),
          if (canTurnOn)
            ListTile(
              leading: const Icon(Icons.person_pin_circle_outlined),
              title: Text("Turn on $peerName's live location"),
              subtitle: Text('$peerName lets you turn it on without '
                  'asking'),
              onTap: () => Navigator.of(ctx).pop('on'),
            ),
          const SizedBox(height: kSpaceSm),
        ],
      ),
    ),
  );
  if (choice == null || !context.mounted) return;
  if (choice == 'on') {
    return turnOnLiveLocation(context, live!, peerUserId!, peerName);
  }
  await send(choice == 'live');
}

/// Remote on (SYNC_PROTOCOL §21.2): how long, then ask [peer]'s phone,
/// which starts only if it still allows us.
Future<void> turnOnLiveLocation(
  BuildContext context,
  LiveLocation live,
  String peer,
  String name,
) async {
  final duration = await pickLiveDuration(context,
      title: "Turn on $name's live location for");
  if (duration == null || !context.mounted) return;
  await live.remote(peer, duration);
  if (context.mounted) {
    _toast(context, "Asked $name's phone to share. It starts when their "
        'phone gets the message.');
  }
}

/// 15 minutes, 1 hour or 8 hours ([kLiveDurations]).
Future<Duration?> pickLiveDuration(
  BuildContext context, {
  required String title,
}) =>
    showModalBottomSheet<Duration>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                  kSpaceMd, kSpaceMd, kSpaceMd, kSpaceSm),
              child: Text(title, style: Theme.of(ctx).textTheme.titleMedium),
            ),
            for (final d in kLiveDurations)
              ListTile(
                leading: const Icon(Icons.timer_outlined),
                title: Text(liveDurationLabel(d)),
                onTap: () => Navigator.of(ctx).pop(d),
              ),
            const Padding(
              padding: EdgeInsets.fromLTRB(kSpaceMd, 0, kSpaceMd, kSpaceMd),
              child: Text('You can stop sharing at any time.'),
            ),
          ],
        ),
      ),
    );

/// Location access, then the position now (the one-shot location's
/// path), then the share; the service sends the rest.
Future<void> shareLiveLocation(
  BuildContext context,
  String channelId,
  Duration duration,
) async {
  final live = LiveLocation.instance;
  if (live == null) return;
  if (!await Permission.locationWhenInUse.request().isGranted) {
    if (context.mounted) {
      _toast(context, 'Vartalap needs location access to share where you are');
    }
    return;
  }
  // Android 13+: the ongoing notification, with its Stop, needs this.
  await Permission.notification.request();
  if (!context.mounted) return;
  _toast(context, 'Finding your location…');
  final point = await currentLocation();
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).hideCurrentSnackBar();
  if (point == null) {
    _toast(context, "Couldn't get your location. Is location turned on?");
    return;
  }
  final started = await live.share(channelId, duration, point: point);
  if (started != 'started' && context.mounted) {
    _toast(context, "Couldn't start live location. Please try again.");
  }
}

/// WhatsApp's Send location: a map of where you are, then Share live
/// location or Send your current location, and with [canRequest]
/// Request location. Pops the [GeoPoint] to send, [kShareLive] for
/// live, [kRequest], or null.
class SendLocationScreen extends StatefulWidget {
  /// Injected by tests; defaults to the phone's position.
  final Future<GeoPoint?> Function()? locate;
  final bool canRequest;

  const SendLocationScreen({super.key, this.locate, this.canRequest = false});

  static const kShareLive = 'live';
  static const kRequest = 'request';

  @override
  State<SendLocationScreen> createState() => _SendLocationScreenState();
}

class _SendLocationScreenState extends State<SendLocationScreen> {
  GeoPoint? _point;
  String? _problem;

  @override
  void initState() {
    super.initState();
    _locate();
  }

  Future<void> _locate() async {
    setState(() => _problem = null);
    final locate = widget.locate;
    final allowed = locate != null ||
        await Permission.locationWhenInUse.request().isGranted;
    final point = allowed ? await (locate ?? currentLocation)() : null;
    if (!mounted) return;
    setState(() {
      _point = point;
      _problem = point != null
          ? null
          : allowed
              ? "Couldn't get your location. Is location turned on?"
              : 'Vartalap needs location access to share where you are';
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final p = _point;
    final problem = _problem;
    return Scaffold(
      appBar: AppBar(title: const Text('Send location')),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: p != null
                ? LocationMap(point: p, zoom: 17)
                : Center(
                    child: problem == null
                        ? const Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              CircularProgressIndicator(),
                              SizedBox(height: kSpaceMd),
                              Text('Finding your location…'),
                            ],
                          )
                        : Padding(
                            padding: const EdgeInsets.all(kSpaceLg),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(problem, textAlign: TextAlign.center),
                                const SizedBox(height: kSpaceSm),
                                TextButton(
                                  onPressed: _locate,
                                  child: const Text('Try again'),
                                ),
                              ],
                            ),
                          ),
                  ),
          ),
          SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ListTile(
                  leading: CircleAvatar(
                    backgroundColor: scheme.primary,
                    foregroundColor: scheme.onPrimary,
                    child: const Icon(Icons.share_location),
                  ),
                  title: const Text('Share live location'),
                  subtitle: const Text('This chat sees where you are, for as '
                      'long as you choose'),
                  onTap: () => Navigator.of(context)
                      .pop(SendLocationScreen.kShareLive),
                ),
                ListTile(
                  enabled: p != null,
                  leading: CircleAvatar(
                    backgroundColor: scheme.primary,
                    foregroundColor: scheme.onPrimary,
                    child: const Icon(Icons.my_location),
                  ),
                  title: const Text('Send your current location'),
                  subtitle: Text(p?.accuracyM == null
                      ? 'Only where you are now'
                      : 'Accurate to ${p!.accuracyM!.round()} m'),
                  onTap: () => Navigator.of(context).pop(p),
                ),
                if (widget.canRequest)
                  ListTile(
                    leading: CircleAvatar(
                      backgroundColor: scheme.primary,
                      foregroundColor: scheme.onPrimary,
                      child: const Icon(Icons.person_pin_circle_outlined),
                    ),
                    title: const Text('Request location'),
                    subtitle:
                        const Text('Ask them to share where they are'),
                    onTap: () => Navigator.of(context)
                        .pop(SendLocationScreen.kRequest),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// WhatsApp asks before a share stops. [messageIds]: this phone's shares
/// to stop, one but for a chat shared in twice.
Future<void> confirmStopSharing(
  BuildContext context,
  LiveLocation live,
  Iterable<String> messageIds,
) async {
  final stop = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Stop sharing live location?'),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(ctx).pop(true),
          child: const Text('Stop'),
        ),
      ],
    ),
  );
  if (stop != true) return;
  for (final id in messageIds) {
    await live.stop(id);
  }
}

/// What the chat's live location map keeps in view as positions arrive.
enum _View { everyone, selected, free }

/// The chat's live location map, WhatsApp's way: everyone sharing in the
/// chat (this phone too), each as their photo on the map, kept up to date
/// as positions arrive; below, a row per person (Asha, Live until 10:42,
/// Updated 2 min ago) that centres the map on them, then Open in Maps
/// and, while this phone shares here, Stop sharing. Opened from the
/// bubble of [messageId], which stays on the map even once it ended.
class LiveLocationScreen extends StatefulWidget {
  final String messageId;
  final LiveLocation live;

  /// Names and photos as the chat has them; "You" for this phone.
  final String Function(String userId)? nameOf;
  final String? Function(String userId)? photoOf;

  const LiveLocationScreen({
    super.key,
    required this.messageId,
    required this.live,
    this.nameOf,
    this.photoOf,
  });

  @override
  State<LiveLocationScreen> createState() => _LiveLocationScreenState();
}

class _LiveLocationScreenState extends State<LiveLocationScreen> {
  /// The chat's running shares, oldest first, and the bubble's own.
  List<LiveShareRow> _shares = const [];
  bool _loaded = false;
  bool _mapReady = false;

  /// The person Open in Maps opens: the bubble's at first, then a tapped
  /// row's.
  late String _selected = widget.messageId;
  _View _view = _View.everyone;
  StreamSubscription<Set<String>>? _changes;
  Timer? _clock;
  final _map = MapController();

  @override
  void initState() {
    super.initState();
    _changes = widget.live.store.tableChanges
        .where((t) => t.contains('messages'))
        .listen((_) => _load());
    _clock = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() {});
    });
    _load();
  }

  @override
  void dispose() {
    _changes?.cancel();
    _clock?.cancel();
    _map.dispose();
    super.dispose();
  }

  String get _self => widget.live.selfUserId;

  String _name(String userId) =>
      userId == _self ? 'You' : widget.nameOf?.call(userId) ?? 'Contact';

  Future<void> _load() async {
    final live = widget.live;
    final row = await live.store.fetchMessage(widget.messageId);
    final tapped = LiveShare.parse(row?.body);
    final shares =
        row == null ? <LiveShareRow>[] : await live.sharesIn(row.channelId);
    // An ended share stays on the map for its bubble, unless its sharer
    // shares here again.
    if (row != null &&
        tapped != null &&
        !shares.any((s) => s.author == row.authorUserId)) {
      shares.insert(0, (
        messageId: row.messageId,
        channelId: row.channelId,
        author: row.authorUserId,
        share: tapped,
      ));
    }
    if (!mounted) return;
    setState(() {
      // You first, as WhatsApp lists it.
      _shares = [
        ...shares.where((s) => s.author == _self),
        ...shares.where((s) => s.author != _self),
      ];
      _loaded = true;
      if (!shares.any((s) => s.messageId == _selected) && shares.isNotEmpty) {
        _selected = _shares.first.messageId;
      }
    });
    _keepInView();
  }

  List<LiveShareRow> get _onMap =>
      [for (final s in _shares) if (s.share.point != null) s];

  /// Positions came: the map follows what the viewer chose.
  void _keepInView() {
    if (!_mapReady) return;
    final on = _onMap;
    if (on.isEmpty) return;
    LatLng at(LiveShareRow s) => LatLng(s.share.point!.lat, s.share.point!.lng);
    switch (_view) {
      case _View.everyone when on.length > 1:
        _map.fitCamera(CameraFit.coordinates(
          coordinates: [for (final s in on) at(s)],
          padding: kPinsPadding,
          maxZoom: 16,
        ));
      case _View.everyone || _View.selected:
        final s = on.where((s) => s.messageId == _selected).firstOrNull ??
            on.first;
        _map.move(at(s), _view == _View.everyone ? 16 : _map.camera.zoom);
      case _View.free:
        break;
    }
  }

  void _showEveryone() {
    setState(() => _view = _View.everyone);
    _keepInView();
  }

  void _select(String messageId) {
    setState(() {
      _selected = messageId;
      _view = _View.selected;
    });
    _keepInView();
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    final now = DateTime.now().millisecondsSinceEpoch;
    final on = _onMap;
    final selected =
        _shares.where((s) => s.messageId == _selected).firstOrNull;
    final mine = [
      for (final s in _shares)
        if (s.author == _self && s.share.liveAt(now)) s.messageId
    ];
    final focus = on.where((s) => s.messageId == _selected).firstOrNull ??
        on.firstOrNull;
    return Scaffold(
      appBar: AppBar(title: const Text('Live location')),
      body: _shares.isEmpty
          ? Center(
              child: _loaded
                  ? const Text('This live location is no longer in the chat')
                  : const CircularProgressIndicator())
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: focus == null
                      ? Icon(Icons.share_location,
                          size: 72, color: scheme.primary)
                      : Stack(
                          children: [
                            LocationMap(
                              point: focus.share.point!,
                              pins: [
                                for (final s in on)
                                  (
                                    point: s.share.point!,
                                    pin: PersonPin(
                                      userId: s.author,
                                      name: _name(s.author),
                                      photo: widget.photoOf?.call(s.author),
                                    ),
                                  ),
                              ],
                              interactive: true,
                              showAll: true,
                              controller: _map,
                              onReady: () => _mapReady = true,
                              onUserMove: () => _view = _View.free,
                            ),
                            Positioned(
                              top: kSpaceMd,
                              right: kSpaceMd,
                              child: FloatingActionButton.small(
                                heroTag: null,
                                tooltip: on.length > 1
                                    ? 'Show everyone'
                                    : 'Centre the map',
                                onPressed: _showEveryone,
                                child: Icon(on.length > 1
                                    ? Icons.zoom_out_map
                                    : Icons.center_focus_strong),
                              ),
                            ),
                          ],
                        ),
                ),
                ConstrainedBox(
                  constraints: BoxConstraints(
                      maxHeight: MediaQuery.sizeOf(context).height * 0.3),
                  // A few people at most: every row built, scrolling.
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(vertical: kSpaceXs),
                    child: Column(children: [
                      for (final s in _shares)
                        ListTile(
                          selected:
                              _shares.length > 1 && s.messageId == _selected,
                          selectedTileColor:
                              scheme.primary.withValues(alpha: 0.08),
                          leading: Avator(
                            text: initialsName(
                                context, s.author, _name(s.author)),
                            width: 48,
                            height: 48,
                            avatarUrl: widget.photoOf?.call(s.author),
                            seed: personSeed(context, s.author),
                          ),
                          title: Text(_name(s.author),
                              style: text.titleLarge,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis),
                          // Two lines: at this size one would break
                          // anywhere.
                          subtitle: Text(
                              '${liveUntilLabel(context, s.share, now)}\n'
                              '${liveUpdatedLabel(context, s.share.atMs, now)}',
                              style: text.titleMedium
                                  ?.copyWith(color: scheme.onSurfaceVariant)),
                          onTap: () => _select(s.messageId),
                        ),
                    ]),
                  ),
                ),
                SafeArea(
                  top: false,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(
                        kSpaceMd, 0, kSpaceMd, kSpaceMd),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (selected?.share.point case final p?)
                          FilledButton.icon(
                            style: FilledButton.styleFrom(
                                minimumSize: const Size.fromHeight(56)),
                            onPressed: () => openInMaps(p),
                            icon: const Icon(Icons.map_outlined),
                            label: const Text('Open in Maps'),
                          ),
                        if (mine.isNotEmpty) ...[
                          const SizedBox(height: kSpaceSm),
                          OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              minimumSize: const Size.fromHeight(48),
                              foregroundColor: scheme.error,
                            ),
                            onPressed: () =>
                                confirmStopSharing(context, widget.live, mine),
                            icon: const Icon(Icons.stop_circle_outlined),
                            label: const Text('Stop sharing'),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            ),
    );
  }
}
