/// New-chat picker — two tabs.
///
/// Contacts tab: pick a contact to start (or resume) a DM; under them,
/// WhatsApp's "Invite to Vartalap": the address book's people not on
/// Vartalap, each invited over WhatsApp, SMS, or anything else the
/// invite is copied or shared to ([showInvite]). One search
/// box filters both, looks a username up on Vartalap as it is typed
/// (Telegram's global search, decision 291), and offers to refresh the
/// list (decision 287).
/// Groups tab: pinned "New group" row at the top, then the list of
/// groups the current user is in. Tap a group to open it (re-enter
/// after clearing messages, or jump into a silent group).
///
/// The chat list shows only channels with messages (active
/// conversations). The Groups tab is the canonical surface for "groups
/// I'm in regardless of message state."
library vartalap.screens.new_chat;

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:vartalap/screens/chat/chat.dart';
import 'package:vartalap/screens/contact_info/contact_info.dart';
import 'package:vartalap/screens/group_create/group_create.dart';
import 'package:vartalap/screens/qr/qr.dart';
import 'package:vartalap/services/auth_service.dart';
import 'package:vartalap/services/chat_service.dart';
import 'package:vartalap/services/device_contacts.dart';
import 'package:vartalap/theme/theme.dart';
import 'package:vartalap/widgets/avator.dart';
import 'package:vartalap/widgets/compact_tiles.dart';
import 'package:vartalap/utils/username.dart';
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_transport/vartalap_transport.dart';
import 'package:vartalap/services/tester_log.dart';

/// What an invite says (the owner's words).
const String kInviteText = "Let's chat on Vartalap, a private messenger. "
    'Get it here: https://vartalap.one9x.org';

/// WhatsApp's click to chat with [phone] (E.164), [kInviteText] filled
/// in: the number is digits only, no "+". Without a number WhatsApp asks
/// who to send it to.
List<Uri> whatsAppInviteUris(String? phone) {
  final digits = (phone ?? '').replaceAll(RegExp(r'[^0-9]'), '');
  final text = Uri.encodeComponent(kInviteText);
  return [
    Uri.parse('https://wa.me/$digits?text=$text'),
    // for a WhatsApp that does not open its own links (a phone setting)
    Uri.parse('whatsapp://send?${digits.isEmpty ? '' : 'phone=$digits&'}'
        'text=$text'),
  ];
}

/// [phone] as the tester log may have it, "91…, 12 digits": enough to see
/// a wrong country code, which WhatsApp takes for someone not on it.
String numberShape(String? phone) {
  final digits = (phone ?? '').replaceAll(RegExp(r'[^0-9]'), '');
  return digits.length < 8
      ? 'no number'
      : '${digits.substring(0, 2)}…, ${digits.length} digits';
}

/// Ways to send [kInviteText]: to [phone] ([name]'s), or with neither to
/// whoever the user picks there. Each app is asked for by name: a plain
/// `sms:` link offered WhatsApp too, which then took the contact for
/// someone not on WhatsApp.
Future<void> showInvite(BuildContext context, {String? name, String? phone}) {
  final messenger = ScaffoldMessenger.of(context);
  void say(String text) => messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));

  // Tester mode: how it went, never who it was for.
  void log(String line) => TesterLog.instance?.add('invite', line);
  const intents = MethodChannel('vartalap/intents');

  /// [open]'s answer, logged; false when it threw.
  Future<bool> attempt(String what, Future<bool?> Function() open) async {
    try {
      final opened = await open() ?? false;
      log('$what: ${opened ? 'opened' : 'no app took it'}');
      return opened;
    } catch (e) {
      // not its message, which can quote the link and so the number
      log('$what failed: ${e is PlatformException ? e.code : e.runtimeType}');
      return false;
    }
  }

  Future<void> whatsApp() async {
    if (TesterLog.instance?.enabled.value ?? false) {
      final apps = await intents
          .invokeListMethod<String>('whatsApps')
          .catchError((Object _) => null);
      final found = apps == null
          ? 'unknown'
          : apps.isEmpty
              ? 'none'
              : apps.join(', ');
      log('WhatsApp on this phone: $found; to ${numberShape(phone)}');
    }
    for (final uri in whatsAppInviteUris(phone)) {
      // Never a browser: without WhatsApp that would only hand a web page
      // the number.
      if (await attempt(
          '${uri.scheme}://${uri.host}',
          () => launchUrl(uri,
              mode: LaunchMode.externalNonBrowserApplication))) {
        return;
      }
    }
    say("WhatsApp isn't on this phone");
  }

  // `MainActivity`'s `sms` (the default SMS app) and `share`.
  Future<bool> intent(String method) => attempt(
      method,
      () => intents.invokeMethod<bool>(
          method, {'phone': phone ?? '', 'body': kInviteText}));

  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (ctx) {
      Widget way(IconData icon, String title, VoidCallback onTap) => ListTile(
            leading: Icon(icon),
            title: Text(title),
            onTap: () {
              Navigator.of(ctx).pop();
              onTap();
            },
          );
      return SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding:
                    const EdgeInsets.fromLTRB(kSpaceMd, 0, kSpaceMd, kSpaceSm),
                child: Text(name == null ? 'Invite a friend' : 'Invite $name',
                    style: Theme.of(ctx).textTheme.titleLarge),
              ),
              way(Icons.chat_outlined, 'WhatsApp', whatsApp),
              way(Icons.sms_outlined, 'Text message', () async {
                if (!await intent('sms')) {
                  say('No app for text messages found');
                }
              }),
              way(Icons.copy_rounded, 'Copy invite', () async {
                await Clipboard.setData(const ClipboardData(text: kInviteText));
                log('copied');
                say('Invite copied');
              }),
              way(Icons.share_outlined, 'Other apps', () => intent('share')),
            ],
          ),
        ),
      );
    },
  );
}

/// Someone in the address book who is not on Vartalap.
typedef Invitee = ({String name, String phone});

class NewChatScreen extends StatefulWidget {
  final ChatService chatService;
  final AuthService authService;

  /// The address book; replaced by tests.
  final Future<(List<String>, Map<String, String>)> Function() readContacts;

  const NewChatScreen({
    super.key,
    required this.chatService,
    required this.authService,
    this.readContacts = readDeviceContacts,
  });

  @override
  State<NewChatScreen> createState() => _NewChatScreenState();
}

class _NewChatScreenState extends State<NewChatScreen> {
  final _contacts = GlobalKey<_ContactsTabState>();

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('New Chat'),
          actions: [
            // WhatsApp keeps a QR scanner next to "New contact".
            IconButton(
              icon: const Icon(Icons.qr_code_scanner),
              tooltip: 'Scan QR code',
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => QrScreen(
                    authService: widget.authService,
                    chatService: widget.chatService,
                    scan: true,
                  ),
                ),
              ),
            ),
            // WhatsApp's contact picker: ⋮ › Invite a friend, Refresh.
            Builder(
              builder: (context) => PopupMenuButton<void>(
                tooltip: 'More options',
                itemBuilder: (_) => [
                  PopupMenuItem(
                    onTap: () => showInvite(context),
                    child: const Text('Invite a friend'),
                  ),
                  PopupMenuItem(
                    onTap: () {
                      DefaultTabController.of(context).animateTo(0);
                      _contacts.currentState?.refresh();
                    },
                    child: const Text('Refresh'),
                  ),
                ],
              ),
            ),
          ],
          bottom: const TabBar(
            tabs: [
              Tab(text: 'Contacts'),
              Tab(text: 'Groups'),
            ],
          ),
        ),
        // The list's end stays above the system navigation bar.
        body: SafeArea(
          top: false,
          child: TabBarView(
            children: [
              _ContactsTab(
                key: _contacts,
                chatService: widget.chatService,
                authService: widget.authService,
                readContacts: widget.readContacts,
              ),
              _GroupsTab(
                chatService: widget.chatService,
                authService: widget.authService,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Contacts tab
// ---------------------------------------------------------------------------

class _ContactsTab extends StatefulWidget {
  final ChatService chatService;
  final AuthService authService;
  final Future<(List<String>, Map<String, String>)> Function() readContacts;

  const _ContactsTab({
    super.key,
    required this.chatService,
    required this.authService,
    required this.readContacts,
  });

  @override
  State<_ContactsTab> createState() => _ContactsTabState();
}

class _ContactsTabState extends State<_ContactsTab>
    with WidgetsBindingObserver, AutomaticKeepAliveClientMixin {
  /// Kept while Groups shows: no second lookup on a swipe back, and the
  /// menu's Refresh always finds this state.
  @override
  bool get wantKeepAlive => true;

  final _refresher = GlobalKey<RefreshIndicatorState>();

  bool _creating = false;
  Future<PermissionStatus>? _permissionFuture;
  Future<List<ContactRow>>? _contactsFuture;
  PermissionStatus? _lastStatus;

  final TextEditingController _search = TextEditingController();

  /// phone_hash → the number as saved in this phone's address book,
  /// kept in memory only: a row shows it under the name, and the search
  /// matches its digits. Never sent or stored (AUTH_CONTRACT §2.5).
  final Map<String, String> _phoneByHash = {};

  /// The address book's numbers the lookup did not find, by name. Stay
  /// on this phone like every number: only hashes ever leave it.
  List<Invitee> _invitable = const [];

  /// The search as a username: without its "@", lowercased.
  String get _handle =>
      _search.text.trim().replaceFirst(RegExp(r'^@'), '').toLowerCase();

  /// The search could be someone's username, so it can be looked up.
  bool get _isHandle => validateUsername(_handle) == null;

  /// Global search: the username looked up, whether it is running, who
  /// it found, and else what it said; [_keyNeeded] when the handle asks
  /// for a 4-digit key. A pause in typing starts it ([_typing]).
  String? _globalFor;
  bool _lookingUp = false;
  ContactRow? _globalHit;
  String? _globalNote;
  bool _keyNeeded = false;
  Timer? _typing;

  /// Who the address book found, so global search shows no one twice.
  Set<String> _known = const {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _permissionFuture = Permission.contacts.status;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _typing?.cancel();
    _search.dispose();
    super.dispose();
  }

  // Re-check permission when the app returns to foreground — the user may
  // have flipped the toggle in system Settings while we were paused.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _maybeRefreshOnResume();
    }
  }

  Future<void> _maybeRefreshOnResume() async {
    final current = await Permission.contacts.status;
    if (!mounted) return;
    if (current != _lastStatus) {
      _lastStatus = current;
      setState(() {
        _permissionFuture = Future.value(current);
        if (current == PermissionStatus.granted && _contactsFuture == null) {
          _contactsFuture = _fetchAndDiscover();
        }
      });
    }
  }

  void _refreshPermission() {
    setState(() {
      _permissionFuture = Permission.contacts.status;
      _contactsFuture = null;
    });
  }

  void _loadContacts() {
    setState(() {
      _contactsFuture = _fetchAndDiscover();
    });
  }

  /// Manual refresh (⋮ › Refresh, or pulling the list down): every
  /// number not on Vartalap is asked again, past the cooldown (decision
  /// 208), so someone who just joined shows. The list stays up meanwhile.
  Future<void> refresh() => _refresher.currentState?.show() ?? _refreshNow();

  Future<void> _refreshNow() async {
    if (_lastStatus != PermissionStatus.granted) return;
    final next = _fetchAndDiscover(fresh: true);
    setState(() {
      _contactsFuture = next;
    });
    try {
      await next;
    } catch (_) {
      // the list shows the error, with Retry
    }
  }

  /// [fresh]: skip the cooldown. Opening Contacts keeps it: looking up
  /// thousands of numbers each time made the screen too slow to use.
  Future<List<ContactRow>> _fetchAndDiscover({bool fresh = false}) async {
    final (phones, names) = await widget.readContacts();
    _phoneByHash
      ..clear()
      ..addEntries(phones
          .map((p) => MapEntry(sha256.convert(utf8.encode(p)).toString(), p)));
    final found = await widget.chatService.discoverContacts(
      normalizedPhones: phones,
      contactBookNamesByPhone: names,
      cooldown: !fresh,
    );
    _known = {for (final c in found) c.userId};
    final me = widget.authService.currentUserId;
    // Someone on Vartalap with a second number (a landline) is not
    // invited: their saved name is already among the found.
    final onVartalap = {for (final c in found) c.phoneHash};
    final foundNames = {
      for (final c in found)
        if (c.contactBookName != null) c.contactBookName,
    };
    _invitable = [
      for (final MapEntry(key: hash, value: phone) in _phoneByHash.entries)
        if (!onVartalap.contains(hash) && !foundNames.contains(names[phone]))
          (name: names[phone] ?? phone, phone: phone),
    ]..sort((a, b) {
        // names A-Z, then the numbers saved without one
        final bare = (a.name == a.phone ? 1 : 0) - (b.name == b.phone ? 1 : 0);
        return bare != 0
            ? bare
            : a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
    // WhatsApp: we head the list, to message ourselves.
    return [
      if (me != null)
        ContactRow(
            userId: me,
            username: widget.authService.username,
            displayName: widget.authService.displayName,
            lastRefreshedMs: 0),
      for (final c in found)
        if (c.userId != me) c,
    ];
  }

  /// The invite list under the same search: name or the number's digits.
  List<Invitee> _filterInvites() {
    final q = _search.text.trim().toLowerCase();
    if (q.isEmpty) return _invitable;
    final digits = _digits(q);
    return [
      for (final i in _invitable)
        if (i.name.toLowerCase().contains(q) ||
            (digits.isNotEmpty && i.phone.contains(digits)))
          i,
    ];
  }

  /// A search's digits, to match saved numbers: none when it has
  /// letters, so "dev_test_1" is a username, not every number with a 1.
  static String _digits(String q) => RegExp(r'[a-z]').hasMatch(q)
      ? ''
      : q.replaceAll(RegExp(r'[^0-9]'), '');

  /// Contacts tab filter — contact-book name, `@username`, and the
  /// digits of a number already saved on this device. An unsaved number
  /// is never matched and never shown (mockup c1).
  List<ContactRow> _filter(List<ContactRow> all) {
    final q = _search.text.trim().toLowerCase();
    if (q.isEmpty) return all;
    final digits = _digits(q);
    return all.where((c) {
      if (c.displayLabel.toLowerCase().contains(q)) return true;
      if ((c.username ?? '').toLowerCase().contains(q)) return true;
      if (digits.isNotEmpty && c.phoneHash != null) {
        final phone = _phoneByHash[c.phoneHash];
        if (phone != null && phone.replaceAll('+', '').contains(digits)) {
          return true;
        }
      }
      return false;
    }).toList();
  }

  /// The search box changed: a username is looked up once typing
  /// pauses; anything else clears the last lookup.
  void _onSearch(String _) {
    _typing?.cancel();
    setState(() {
      if (_handle != _globalFor) {
        _globalFor = null;
        _globalHit = null;
        _globalNote = null;
        _keyNeeded = false;
      }
    });
    if (_isHandle) _typing = Timer(_pause, _globalSearch);
  }

  static const _pause = Duration(milliseconds: 500);

  /// Global search: the one in-app route to someone not in the address
  /// book (AUTH_CONTRACT §7.6). The server matches a whole username only,
  /// so this finds the person whose username is typed out.
  Future<void> _globalSearch({String? key}) async {
    _typing?.cancel();
    final handle = _handle;
    if (validateUsername(handle) != null) return;
    setState(() {
      _globalFor = handle;
      _lookingUp = true;
      _globalHit = null;
      _globalNote = null;
    });
    ContactRow? hit;
    String? note;
    var keyNeeded = false;
    try {
      hit = await widget.chatService.findByUsername(handle, key: key);
    } on AuthClientException catch (e) {
      if (e.errorCode == 'USERNAME_KEY_REQUIRED' && key == null) {
        keyNeeded = true;
      } else if (e.statusCode == 404) {
        // §7.6: a wrong key is deliberately indistinguishable from a
        // handle that does not exist, so this copy covers both.
        note = key == null
            ? 'No one on Vartalap uses @$handle'
            : 'No match — check the handle and the key';
      } else {
        note = e.isRateLimited
            ? 'Too many searches. Try again in a minute.'
            : e.message ?? "Couldn't search. Try again.";
      }
    } catch (_) {
      note = "Couldn't search. Try again.";
    }
    // a newer search owns the results
    if (!mounted || handle != _globalFor) return;
    setState(() {
      _lookingUp = false;
      _globalHit = hit;
      _globalNote = note;
      _keyNeeded = keyNeeded;
    });
  }

  Future<void> _enterKey() async {
    final key = await _askKey(_globalFor!);
    if (key != null && mounted) await _globalSearch(key: key);
  }

  void _openContact(ContactRow contact) => Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => ContactInfoScreen(
            contact: contact,
            chatService: widget.chatService,
            authService: widget.authService,
          ),
        ),
      );

  /// The 4-digit key [handle] asks of people who look it up, or null.
  Future<String?> _askKey(String handle) {
    var key = '';
    return showDialog<String>(
      context: context,
      builder: (ctx) {
        void done() => Navigator.of(ctx).pop(key.isEmpty ? null : key);
        return AlertDialog(
          title: Text('@$handle asks for a 4-digit key'),
          content: TextField(
            autofocus: true,
            keyboardType: TextInputType.number,
            maxLength: 4,
            onChanged: (v) => key = v.trim(),
            onSubmitted: (_) => done(),
            decoration: const InputDecoration(
              prefixIcon: Icon(Icons.lock_outline),
              hintText: 'Key',
              counterText: '',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Cancel'),
            ),
            TextButton(onPressed: done, child: const Text('Find')),
          ],
        );
      },
    );
  }

  /// The one search box: the address book by name, @username or number,
  /// and Vartalap by username; Enter searches without waiting.
  Widget _searchField({required bool granted}) => Padding(
        padding:
            const EdgeInsets.fromLTRB(kSpaceMd, kSpaceSm, kSpaceMd, kSpaceXs),
        child: TextField(
          controller: _search,
          autocorrect: false,
          onChanged: _onSearch,
          onSubmitted: (_) {
            if (_isHandle && !_lookingUp) _globalSearch();
          },
          decoration: InputDecoration(
            prefixIcon: const Icon(Icons.search),
            hintText:
                granted ? 'Name, @username or number' : 'Search @username',
            isDense: true,
          ),
        ),
      );

  /// Under the matches while searching: Telegram's "Global search" for
  /// a username, then Refresh, for someone who just joined.
  List<Widget> _searchActions({required bool granted}) {
    if (_search.text.trim().isEmpty) return const [];
    final scheme = Theme.of(context).colorScheme;
    final muted = TextStyle(color: scheme.onSurfaceVariant);
    final hit = _globalHit;
    final global = _isHandle && _globalFor == _handle;
    return [
      if (global && (_lookingUp || hit == null || !_known.contains(hit.userId)))
        Padding(
          padding:
              const EdgeInsets.fromLTRB(kSpaceMd, kSpaceMd, kSpaceMd, kSpaceXs),
          child: Row(
            children: [
              Text('Global search',
                  style: Theme.of(context)
                      .textTheme
                      .titleSmall
                      ?.copyWith(color: scheme.onSurfaceVariant)),
              if (_lookingUp) ...[
                const SizedBox(width: kSpaceSm),
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ],
            ],
          ),
        ),
      if (global && hit != null && !_known.contains(hit.userId))
        _ContactTile(contact: hit, onTap: () => _openContact(hit)),
      if (global && _keyNeeded)
        ListTile(
          leading: CircleAvatar(
            radius: kAvatarMd / 2,
            backgroundColor: scheme.primary,
            foregroundColor: scheme.onPrimary,
            child: const Icon(Icons.lock_outline),
          ),
          title: Text('@$_globalFor'),
          subtitle: Text('Asks for a 4-digit key. Tap to enter it.',
              style: muted),
          onTap: _enterKey,
        ),
      if (global && _globalNote != null)
        Padding(
          padding:
              const EdgeInsets.fromLTRB(kSpaceMd, kSpaceXs, kSpaceMd, kSpaceSm),
          child: Text(_globalNote!, style: muted),
        ),
      if (granted)
        ListTile(
          leading: CircleAvatar(
            radius: kAvatarMd / 2,
            backgroundColor: scheme.primary,
            foregroundColor: scheme.onPrimary,
            child: const Icon(Icons.refresh),
          ),
          title: const Text('Refresh contact list'),
          onTap: refresh,
        ),
    ];
  }

  Future<void> _onContactTap(ContactRow contact) async {
    final localUserId = widget.authService.currentUserId;
    if (localUserId == null) return;
    if (_creating) return;

    setState(() => _creating = true);
    try {
      final channelId = await widget.chatService.startDirectMessage(
        localUserId: localUserId,
        peerUserId: contact.userId,
        peerName: contact.displayLabel,
      );
      if (!mounted) return;
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(
          builder: (_) => ChatScreen(
            channelId: channelId,
            channelName: contact.userId == localUserId
                ? '${contact.shortLabel} (You)'
                : contact.displayLabel,
            channelKind: 'dm',
            chatService: widget.chatService,
            authService: widget.authService,
          ),
        ),
      );
    } catch (e, st) {
      logFailure('Create chat', e, st);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to create chat: $e')),
      );
    } finally {
      if (mounted) setState(() => _creating = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return FutureBuilder<PermissionStatus>(
      future: _permissionFuture,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        final status = snapshot.data;
        _lastStatus = status;
        if (status != PermissionStatus.granted) {
          // The search box stays over the disclosure: a username lookup
          // is the only in-app route to somebody who is not in the
          // address book (AUTH_CONTRACT §7.6), and it needs no contacts
          // permission at all — gating it behind one meant a user who
          // declined could never find anybody, with "Skip" dropping
          // them on the Groups tab instead.
          final actions = _searchActions(granted: false);
          return Column(
            children: [
              _searchField(granted: false),
              Expanded(
                child: actions.isNotEmpty
                    ? compactTiles(ListView(children: actions))
                    : _ContactPermissionDisclosure(
                  status: status,
                  onSkip: () => DefaultTabController.of(context).animateTo(1),
                  onAllow: () async {
                    final granted = await Permission.contacts.request();
                    if (granted == PermissionStatus.granted) {
                      _refreshPermission();
                      _loadContacts();
                    } else {
                      setState(() {
                        _permissionFuture = Future.value(granted);
                      });
                    }
                  },
                  onOpenSettings: () async {
                    await openAppSettings();
                    _refreshPermission();
                  },
                ),
              ),
            ],
          );
        }
        // Permission granted — fetch on first build.
        _contactsFuture ??= _fetchAndDiscover();
        return Column(
          children: [
            _searchField(granted: true),
            Expanded(
              child: _ContactsList(
                contactsFuture: _contactsFuture!,
                creating: _creating,
                onTap: _onContactTap,
                refresher: _refresher,
                onRefresh: _refreshNow,
                filter: _filter,
                phones: _phoneByHash,
                invites: _filterInvites,
                onInvite: ([who]) =>
                    showInvite(context, name: who?.name, phone: who?.phone),
                query: _search.text.trim(),
                actions: _searchActions(granted: true),
                selfUserId: widget.authService.currentUserId,
              ),
            ),
          ],
        );
      },
    );
  }
}

class _ContactsList extends StatelessWidget {
  final Future<List<ContactRow>> contactsFuture;
  final bool creating;
  final ValueChanged<ContactRow> onTap;
  final GlobalKey<RefreshIndicatorState> refresher;
  final Future<void> Function() onRefresh;
  final List<ContactRow> Function(List<ContactRow>) filter;

  /// phone_hash → the number saved in the address book.
  final Map<String, String> phones;

  /// The invite section's rows, read once the lookup is done.
  final List<Invitee> Function() invites;

  /// With no one named, whoever the user picks in the app it goes to.
  final void Function([Invitee? who]) onInvite;

  /// What is being searched for, and the rows offered under its
  /// matches, above the invite section (which can run to thousands).
  final String query;
  final List<Widget> actions;

  /// Our row, "Name (You)".
  final String? selfUserId;

  const _ContactsList({
    required this.contactsFuture,
    required this.creating,
    required this.onTap,
    required this.refresher,
    required this.onRefresh,
    required this.filter,
    required this.phones,
    required this.invites,
    required this.onInvite,
    required this.query,
    required this.actions,
    required this.selfUserId,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return FutureBuilder<List<ContactRow>>(
      future: contactsFuture,
      builder: (context, snapshot) {
        // A refresh keeps the rows it has on screen.
        if (snapshot.connectionState == ConnectionState.waiting &&
            (snapshot.data?.isEmpty ?? true)) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(kSpaceLg),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Container(
                    width: 72,
                    height: 72,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: scheme.errorContainer,
                    ),
                    child: Icon(
                      Icons.error_outline_rounded,
                      size: 36,
                      color: scheme.onErrorContainer,
                    ),
                  ),
                  const SizedBox(height: kSpaceMd),
                  Text(
                    'Could not load contacts',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: kSpaceSm),
                  Text(
                    '${snapshot.error}',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                  ),
                  const SizedBox(height: kSpaceLg),
                  ElevatedButton.icon(
                    onPressed: onRefresh,
                    icon: const Icon(Icons.refresh),
                    label: const Text('Retry'),
                  ),
                ],
              ),
            ),
          );
        }

        final contacts = filter(snapshot.data ?? []);
        final invites = this.invites();
        if (contacts.isEmpty && invites.isEmpty && query.isEmpty) {
          return Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(kSpaceLg),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 96,
                    height: 96,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: scheme.primaryContainer.withValues(alpha: 0.3),
                    ),
                    child: Icon(
                      Icons.people_outline_rounded,
                      size: 48,
                      color: scheme.primary,
                    ),
                  ),
                  const SizedBox(height: kSpaceMd),
                  Text(
                    'No contacts found',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: kSpaceSm),
                  Text(
                    'None of your contacts are on Vartalap yet.',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                  ),
                  const SizedBox(height: kSpaceLg),
                  TextButton.icon(
                    onPressed: onRefresh,
                    icon: const Icon(Icons.refresh),
                    label: const Text('Refresh'),
                  ),
                ],
              ),
            ),
          );
        }

        final head = [
          if (contacts.isEmpty && invites.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                  kSpaceMd, kSpaceMd, kSpaceMd, kSpaceSm),
              child: Text(
                'No contacts match “$query”',
                style: Theme.of(context)
                    .textTheme
                    .bodyMedium
                    ?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ),
          ...actions,
        ];
        final anyone = query.isEmpty;
        final header = invites.isNotEmpty || anyone;
        // Lazy: an address book of thousands builds only what shows.
        return RefreshIndicator(
          key: refresher,
          onRefresh: onRefresh,
          child: compactTiles(ListView.builder(
            // pull-to-refresh with only a few rows too
            physics: const AlwaysScrollableScrollPhysics(),
            itemCount: contacts.length +
                head.length +
                (header ? 1 : 0) +
                (anyone ? 1 : 0) +
                invites.length,
            itemBuilder: (ctx, i) {
              if (i < contacts.length) {
                final contact = contacts[i];
                return _ContactTile(
                  contact: contact,
                  self: contact.userId == selfUserId,
                  phone: phones[contact.phoneHash],
                  onTap: creating ? null : () => onTap(contact),
                );
              }
              i -= contacts.length;
              if (i < head.length) return head[i];
              i -= head.length;
              if (i == 0) {
                return Padding(
                  padding: const EdgeInsets.fromLTRB(
                      kSpaceMd, kSpaceSm, kSpaceMd, kSpaceXs),
                  child: Text(
                    'Invite to Vartalap',
                    style: Theme.of(context)
                        .textTheme
                        .titleSmall
                        ?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                );
              }
              if (anyone && --i == 0) {
                return ListTile(
                  leading: const CircleAvatar(
                    radius: kAvatarMd / 2,
                    child: Icon(Icons.person_add_alt_1_rounded),
                  ),
                  title: const Text('Invite a friend'),
                  subtitle: const Text('Copy the invite or send it in any app'),
                  onTap: onInvite,
                );
              }
              final who = invites[i - 1];
              return _InviteTile(who: who, onInvite: () => onInvite(who));
            },
          )),
        );
      },
    );
  }
}

class _ContactTile extends StatelessWidget {
  final ContactRow contact;

  /// The number as saved in the address book, if it is.
  final String? phone;
  final VoidCallback? onTap;

  /// "Name (You)", to message ourselves.
  final bool self;
  const _ContactTile(
      {required this.contact, this.phone, this.onTap, this.self = false});

  @override
  Widget build(BuildContext context) {
    final name = contact.shortLabel;
    // "Name (@username)", saved or not (decision 287); just "@username"
    // when that is all there is.
    final title = self
        ? '$name (You)'
        : contact.username != null && !name.startsWith('@')
            ? '$name (@${contact.username})'
            : name;
    final phone = self ? 'Message yourself' : this.phone;
    return ListTile(
      leading: Avator(
        text: name,
        seed: personSeed(context, contact.userId),
        width: kAvatarMd,
        height: kAvatarMd,
      ),
      title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: phone == null
          ? null
          : Text(
              phone,
              maxLines: 1,
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
      onTap: onTap,
    );
  }
}

/// An address-book entry not on Vartalap: its name, the number (the
/// user's own, from their own address book), and Invite.
class _InviteTile extends StatelessWidget {
  final Invitee who;
  final VoidCallback onInvite;
  const _InviteTile({required this.who, required this.onInvite});

  @override
  Widget build(BuildContext context) => ListTile(
        leading: Avator(
          text: who.name,
          seed: who.phone,
          width: kAvatarMd,
          height: kAvatarMd,
        ),
        title: Text(who.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: who.name == who.phone ? null : Text(who.phone),
        trailing: TextButton(onPressed: onInvite, child: const Text('Invite')),
        onTap: onInvite,
      );
}

// ---------------------------------------------------------------------------
// Permission disclosure (Play Store-compliant in-app prompt before the
// system permission dialog).
// ---------------------------------------------------------------------------

class _ContactPermissionDisclosure extends StatelessWidget {
  final PermissionStatus? status;
  final VoidCallback onSkip;
  final VoidCallback onAllow;
  final VoidCallback onOpenSettings;

  const _ContactPermissionDisclosure({
    required this.status,
    required this.onSkip,
    required this.onAllow,
    required this.onOpenSettings,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final permanentlyDenied = status == PermissionStatus.permanentlyDenied;

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(kSpaceLg),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Container(
              width: 96,
              height: 96,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: scheme.primaryContainer.withValues(alpha: 0.3),
              ),
              child: Icon(
                Icons.contacts_rounded,
                size: 48,
                color: scheme.primary,
              ),
            ),
            const SizedBox(height: kSpaceMd),
            Text(
              'Contact Permission Required',
              textAlign: TextAlign.center,
              style: text.titleLarge,
            ),
            const SizedBox(height: kSpaceMd),
            Text(
              'Vartalap needs to access your contacts to show you which of your contacts are using Vartalap.',
              textAlign: TextAlign.center,
              style: text.bodyMedium,
            ),
            const SizedBox(height: kSpaceSm),
            Text(
              'Only phone numbers (hashed with SHA-256) are sent to our server to find matches. Your contact names, photos, and other details stay on this device.',
              textAlign: TextAlign.center,
              style: text.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: kSpaceSm),
            Text(
              'Phone number hashes are not stored on our servers — they are only used during the lookup.',
              textAlign: TextAlign.center,
              style: text.bodySmall?.copyWith(
                fontStyle: FontStyle.italic,
                color: scheme.onSurfaceVariant,
              ),
            ),
            if (permanentlyDenied) ...[
              const SizedBox(height: kSpaceMd),
              Container(
                padding: const EdgeInsets.all(kSpaceMd),
                decoration: BoxDecoration(
                  color: scheme.errorContainer.withValues(alpha: 0.4),
                  borderRadius: BorderRadius.circular(kRadiusMd),
                ),
                child: Text(
                  'Contacts permission was denied. Open Settings to enable it.',
                  textAlign: TextAlign.center,
                  style: text.bodySmall?.copyWith(
                    color: scheme.onErrorContainer,
                  ),
                ),
              ),
            ],
            const SizedBox(height: kSpaceLg),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                TextButton(
                  onPressed: onSkip,
                  child: const Text('Skip'),
                ),
                if (permanentlyDenied)
                  FilledButton.icon(
                    onPressed: onOpenSettings,
                    icon: const Icon(Icons.settings),
                    label: const Text('Open Settings'),
                  )
                else
                  FilledButton.icon(
                    onPressed: onAllow,
                    icon: const Icon(Icons.lock_open),
                    label: const Text('Allow'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Groups tab
// ---------------------------------------------------------------------------

class _GroupsTab extends StatefulWidget {
  final ChatService chatService;
  final AuthService authService;

  const _GroupsTab({
    required this.chatService,
    required this.authService,
  });

  @override
  State<_GroupsTab> createState() => _GroupsTabState();
}

class _GroupsTabState extends State<_GroupsTab> {
  /// Created once so this tab's own rebuilds don't resubscribe and
  /// re-run the underlying SQL query.
  Stream<List<ChannelListEntry>>? _groupsStream;

  @override
  void initState() {
    super.initState();
    final userId = widget.authService.currentUserId;
    if (userId != null) {
      _groupsStream =
          widget.chatService.watchMemberChannels(userId: userId, kind: 'group');
    }
  }

  void _openGroup(BuildContext context, ChannelListEntry entry) {
    Navigator.of(context).pushReplacement(
      MaterialPageRoute(
        builder: (_) => ChatScreen(
          channelId: entry.channelId,
          channelName: entry.title,
          channelKind: 'group',
          chatService: widget.chatService,
          authService: widget.authService,
        ),
      ),
    );
  }

  void _newGroup(BuildContext context) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => GroupCreateScreen(
          chatService: widget.chatService,
          authService: widget.authService,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final userId = widget.authService.currentUserId;
    if (userId == null) {
      return const Center(child: Text('Not signed in.'));
    }

    return StreamBuilder<List<ChannelListEntry>>(
      stream: _groupsStream,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting &&
            !snapshot.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        final groups = snapshot.data ?? const [];

        return compactTiles(ListView.separated(
          itemCount: groups.length + 1,
          separatorBuilder: (_, __) => const Divider(height: 1),
          itemBuilder: (ctx, i) {
            // Pinned action at the top.
            if (i == 0) {
              return ListTile(
                leading: CircleAvatar(
                  radius: kAvatarMd / 2,
                  backgroundColor: scheme.primaryContainer,
                  child: Icon(
                    Icons.group_add,
                    color: scheme.onPrimaryContainer,
                  ),
                ),
                title: const Text('New group'),
                onTap: () => _newGroup(context),
              );
            }
            final group = groups[i - 1];
            return _GroupTile(
              entry: group,
              onTap: () => _openGroup(context, group),
            );
          },
        ));
      },
    );
  }
}

class _GroupTile extends StatelessWidget {
  final ChannelListEntry entry;
  final VoidCallback onTap;
  const _GroupTile({required this.entry, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final name = entry.title;
    return ListTile(
      leading: Avator(
        text: name,
        seed: entry.channelId,
        avatarUrl: entry.avatarUrl,
        isGroup: true,
        width: kAvatarMd,
        height: kAvatarMd,
      ),
      title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
      onTap: onTap,
    );
  }
}
