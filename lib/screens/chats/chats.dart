/// Chat list — reactive over `chatService.watchChannels()`.
///
/// One merged inbox (frame a1). Long-press starts WhatsApp's selection
/// mode: the app bar becomes a contextual bar whose Pin, Delete and
/// Mute act on every selected chat, with Clear history and Select all
/// in its overflow. All of them are local-only.
///
/// Above the rows, as in WhatsApp: a search bar (chat names, then
/// messages across every chat) and the All / Unread / Groups chips.
/// Frame b's (3.1) Personal and Other are two more chips over the same
/// rows, not a redesign — see [_ChatFilter]. After them, a chip per label
/// (decision 223: the 1:1 chats with its people) and + to manage them.
library vartalap.screens.chats.chats;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:vartalap/config/config_store.dart';
import 'package:vartalap/screens/chat/chat.dart';
import 'package:vartalap/screens/chat/rich_messages.dart';
import 'package:vartalap/screens/chat_info/chat_info.dart' show ChatAvatarPeek;
import 'package:vartalap/screens/new_chat/new_chat.dart';
import 'package:vartalap/screens/group_create/group_create.dart';
import 'package:vartalap/screens/labels/labels.dart';
import 'package:vartalap/screens/invites/invites.dart';
import 'package:vartalap/screens/settings/settings.dart';
import 'package:vartalap/screens/starred/starred.dart';
import 'package:vartalap/screens/battery/background_access.dart';
import 'package:vartalap/screens/settings/backup.dart';
import 'package:vartalap/screens/chats/connection_banner.dart';
import 'package:vartalap/screens/update/app_update.dart';
import 'package:vartalap/services/auth_service.dart';
import 'package:vartalap/services/chat_service.dart';
import 'package:vartalap/theme/theme.dart';
import 'package:vartalap/widgets/avator.dart';
import 'package:vartalap/widgets/chat_action_sheets.dart';
import 'package:vartalap/widgets/Inherited/app_services.dart';
import 'package:vartalap/utils/attachment_text.dart';
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

class ChatsScreen extends StatefulWidget {
  final ChatService chatService;
  final AuthService authService;
  final ConfigStore config;
  const ChatsScreen({
    super.key,
    required this.chatService,
    required this.authService,
    required this.config,
  });

  @override
  State<ChatsScreen> createState() => _ChatsScreenState();
}

class _ChatsScreenState extends State<ChatsScreen> {
  /// Created once so rebuilds don't resubscribe and re-run the
  /// underlying SQL query.
  late final Stream<List<ChannelListEntry>> _channelsStream =
      widget.chatService.watchChannels().asyncMap((rows) async {
    // Re-read with every emission: a contact sync renames people
    // without touching the chat list, so a once-only read goes stale.
    final contacts = await widget.chatService.discoverContacts();
    // Short: a preview is one line, and the message has to fit on it.
    _senderLabels = {for (final c in contacts) c.userId: c.shortLabel};
    return rows;
  });

  /// author userId → [ContactRow.shortLabel], for the "Vikram:"
  /// sender prefix on group rows. A channel row resolves its own title
  /// through [ChannelListEntry.title]; the *author* of its preview is
  /// a third party the row has no contact for, so it is resolved here
  /// against the local contacts cache — same resolver, different key.
  Map<String, String> _senderLabels = const {};

  /// Chats picked by long-press, in WhatsApp's selection mode. Empty
  /// means not selecting.
  final Set<String> _selectedIds = {};

  _ChatFilter _filter = _ChatFilter.all;

  /// Decision 223: a label chip picked instead of [_filter]'s.
  int? _labelId;
  List<Label> _labels = const [];
  StreamSubscription<List<Label>>? _labelsSub;

  /// The picked label, null when none is (or it was deleted).
  Label? get _label =>
      _labels.where((l) => l.labelId == _labelId).firstOrNull;

  bool _keeps(ChannelListEntry e) {
    if (_labelId == null) return _filter.keeps(e);
    return e.kind == 'one_to_one' &&
        (_label?.userIds.contains(e.peerContact?.userId) ?? false);
  }

  @override
  void initState() {
    super.initState();
    _labelsSub = widget.chatService
        .watchLabels()
        .listen((labels) => setState(() => _labels = labels));
  }

  bool _searchOpen = false;
  final TextEditingController _search = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  Timer? _searchDebounce;

  /// Names match as you type; [_hits] (messages) a beat later.
  String _query = '';
  List<MessageRow> _hits = const [];

  @override
  void dispose() {
    _labelsSub?.cancel();
    _searchDebounce?.cancel();
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // No provider: a standalone widget test.
    final wsTransport = AppServicesProvider.maybeOf(context)?.wsTransport;
    final chatColors = VartalapTheme.chatColorsOf(context);
    final localUserId = widget.authService.currentUserId;

    // Above the Scaffold, because the selection bar needs the rows too.
    return StreamBuilder<List<ChannelListEntry>>(
      stream: _channelsStream,
      builder: (context, snapshot) {
        final channels = snapshot.data ?? const <ChannelListEntry>[];
        // Chats that left the list drop out of the selection.
        final selected = [
          for (final e in channels)
            if (_selectedIds.contains(e.channelId)) e,
        ];
        final rows = [
          for (final e in channels)
            if (_keeps(e)) e,
        ];
        // Back closes the selection or the search first, like WhatsApp.
        return PopScope(
          canPop: selected.isEmpty && !_searchOpen,
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) return;
            if (selected.isNotEmpty) {
              _clearSelection();
            } else {
              _closeSearch();
            }
          },
          child: Scaffold(
            appBar: selected.isNotEmpty
                ? _selectionBar(selected, channels)
                : _searchOpen
                    ? _searchBar()
                    : _buildDefaultAppBar(
                        context, wsTransport, chatColors, channels),
            body: Column(children: [
              AppUpdateBanner(appBuild: widget.config.appBuild),
              ConnectionBanner(
                  ws: wsTransport,
                  rest: AppServicesProvider.maybeOf(context)?.restTransport),
              BackgroundAccessBanner(
                  push: AppServicesProvider.maybeOf(context)?.pushService),
              BackupBanner(backup: AppServicesProvider.maybeOf(context)?.backup),
              // decision 219: whoever wants to chat, above the chats.
              // Hidden, not removed, while selecting or searching: built
              // again it started its query over and popped back in a
              // frame late, pushing the list down.
              Visibility(
                visible: !_searchOpen && selected.isEmpty,
                maintainState: true,
                child: InvitesRow(
                  chatService: widget.chatService,
                  authService: widget.authService,
                ),
              ),
              Expanded(child: Builder(builder: (context) {
                if (snapshot.connectionState == ConnectionState.waiting &&
                    !snapshot.hasData) {
                  return const Center(child: CircularProgressIndicator());
                }
                if (snapshot.hasError) {
                  return Center(child: Text('Error: ${snapshot.error}'));
                }
                if (_searchOpen) {
                  return _searchResults(channels, chatColors, localUserId);
                }
                if (channels.isEmpty) {
                  return const _EmptyChats();
                }
                // The search bar and chips scroll away with the rows.
                return CustomScrollView(
                  slivers: [
                    SliverToBoxAdapter(child: _header()),
                    if (rows.isEmpty)
                      SliverFillRemaining(
                        hasScrollBody: false,
                        child: _noneInFilter(),
                      )
                    else
                      // WhatsApp: no lines between the rows
                      SliverList.builder(
                        itemCount: rows.length,
                        // A row follows its chat when a new message moves
                        // the chat up, instead of every row in between
                        // being handed another chat's avatar and name.
                        findChildIndexCallback: (key) {
                          final i = rows.indexWhere(
                              (e) => ValueKey(e.channelId) == key);
                          return i < 0 ? null : i;
                        },
                        itemBuilder: (ctx, i) {
                          final entry = rows[i];
                          return ChannelTile(
                            key: ValueKey(entry.channelId),
                            entry: entry,
                            chatColors: chatColors,
                            displayName: entry.title,
                            senderPrefix: _senderPrefix(entry, localUserId),
                            eventText: _eventText(entry, localUserId),
                            selected: _selectedIds.contains(entry.channelId),
                            // While selecting, a tap adds or removes a chat.
                            onTap: selected.isEmpty
                                ? () => _openChat(context, entry)
                                : () => _toggleSelected(entry),
                            onLongPress: () => _toggleSelected(entry),
                          );
                        },
                      ),
                  ],
                );
              })),
            ]),
            floatingActionButton: _searchOpen
                ? null
                : FloatingActionButton(
                    onPressed: () => _newChat(context),
                    child: const Icon(Icons.chat),
                  ),
          ),
        );
      },
    );
  }

  void _toggleSelected(ChannelListEntry entry) {
    setState(() {
      if (!_selectedIds.remove(entry.channelId)) {
        _selectedIds.add(entry.channelId);
      }
    });
  }

  void _clearSelection() {
    if (mounted && _selectedIds.isNotEmpty) setState(_selectedIds.clear);
  }

  /// WhatsApp's contextual bar: back and the count on the left; Pin,
  /// Delete and Mute in its order on the right, each acting on every
  /// selected chat. Pin and Mute flip to Unpin and Unmute only when
  /// every selected chat already is.
  AppBar _selectionBar(
    List<ChannelListEntry> sel,
    List<ChannelListEntry> all,
  ) {
    final allPinned = sel.every((e) => e.pinned);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final allMuted = sel.every((e) => e.isMutedAt(nowMs));
    final one = sel.length == 1 ? sel.single : null;
    return AppBar(
      leading: IconButton(
        icon: const Icon(Icons.arrow_back),
        tooltip: 'Back',
        onPressed: _clearSelection,
      ),
      title: Text('${sel.length}'),
      actions: [
        IconButton(
          // ponytail: Material has no crossed-out pin; the filled one
          // reads as "pinned", and the tooltip says Unpin.
          icon: Icon(allPinned ? Icons.push_pin : Icons.push_pin_outlined),
          tooltip: allPinned ? 'Unpin chat' : 'Pin chat',
          onPressed: () async {
            _clearSelection();
            for (final e in sel) {
              await widget.chatService.setPinned(e.channelId, !allPinned);
            }
          },
        ),
        IconButton(
          icon: const Icon(Icons.delete_outline),
          tooltip: 'Delete chat',
          onPressed: () async {
            final deleted = await confirmDeleteChat(
              context: context,
              chatService: widget.chatService,
              channelIds: [for (final e in sel) e.channelId],
              isGroup: one?.kind == 'group',
            );
            if (deleted) _clearSelection();
          },
        ),
        IconButton(
          icon: Icon(
            allMuted
                ? Icons.notifications_outlined
                : Icons.notifications_off_outlined,
          ),
          tooltip: allMuted ? 'Unmute notifications' : 'Mute notifications',
          onPressed: () async {
            if (allMuted) {
              _clearSelection();
              for (final e in sel) {
                await widget.chatService.setMuted(e.channelId, null);
              }
              return;
            }
            final saved = await showMuteSheet(
              context: context,
              chatService: widget.chatService,
              channelIds: [for (final e in sel) e.channelId],
              mutedUntilMs: one?.mutedUntilMs,
            );
            if (saved) _clearSelection();
          },
        ),
        PopupMenuButton<String>(
          iconColor: Theme.of(context).appBarTheme.foregroundColor,
          onSelected: (value) async {
            if (value == 'all') {
              setState(() => _selectedIds.addAll(all.map((e) => e.channelId)));
              return;
            }
            final cleared = await confirmClearHistory(
              context: context,
              chatService: widget.chatService,
              channelId: one!.channelId,
              isGroup: one.kind == 'group',
            );
            if (cleared) _clearSelection();
          },
          itemBuilder: (_) => [
            if (one != null)
              const PopupMenuItem(value: 'clear', child: Text('Clear history')),
            const PopupMenuItem(value: 'all', child: Text('Select all')),
          ],
        ),
      ],
    );
  }

  /// WhatsApp's search bar, then the filter chips.
  Widget _header() {
    final scheme = Theme.of(context).colorScheme;
    Widget chip(String label, bool selected, VoidCallback pick) => Padding(
          padding: const EdgeInsets.only(right: kSpaceSm),
          child: ChoiceChip(
            label: Text(label),
            selected: selected,
            showCheckmark: false,
            // 32dp like WhatsApp's, not padded out to 48
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            shape: const StadiumBorder(),
            side: BorderSide.none,
            backgroundColor: scheme.surfaceContainerHighest,
            selectedColor: scheme.primaryContainer,
            labelStyle: TextStyle(
              color: selected
                  ? scheme.onPrimaryContainer
                  : scheme.onSurfaceVariant,
            ),
            onSelected: (_) => setState(pick),
          ),
        );
    return Padding(
      padding:
          const EdgeInsets.fromLTRB(kSpaceMd, kSpaceSm, kSpaceMd, kSpaceXs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Material(
            color: scheme.surfaceContainerHighest,
            shape: const StadiumBorder(),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: _openSearch,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: kSpaceMd,
                  vertical: 10,
                ),
                child: Row(
                  children: [
                    Icon(Icons.search, color: scheme.onSurfaceVariant),
                    const SizedBox(width: kSpaceMd),
                    Text(
                      'Search',
                      style: TextStyle(
                        fontSize: 16,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: kSpaceSm),
          // One row that scrolls sideways once labels make it long.
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final f in _ChatFilter.values)
                  chip(f.label, _labelId == null && _filter == f, () {
                    _filter = f;
                    _labelId = null;
                  }),
                for (final l in _labels)
                  chip(l.name, _labelId == l.labelId, () {
                    _filter = _ChatFilter.all;
                    _labelId = l.labelId;
                  }),
                ActionChip(
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  avatar: Icon(Icons.add, color: scheme.onSurfaceVariant),
                  label: const Text('Labels'),
                  tooltip: 'Labels',
                  shape: const StadiumBorder(),
                  side: BorderSide.none,
                  backgroundColor: scheme.surfaceContainerHighest,
                  labelStyle: TextStyle(color: scheme.onSurfaceVariant),
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) =>
                          LabelsScreen(chatService: widget.chatService),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// A chip that keeps no rows: say so, with the way back.
  Widget _noneInFilter() {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Text(
          _labelId != null
              ? 'No chats with people in ${_label?.name ?? 'this label'}'
              : _filter == _ChatFilter.unread
                  ? 'No unread chats'
                  : 'No groups',
          style: TextStyle(color: scheme.onSurfaceVariant),
        ),
        TextButton(
          onPressed: () => setState(() {
            _filter = _ChatFilter.all;
            _labelId = null;
          }),
          child: const Text('View all chats'),
        ),
      ],
    );
  }

  void _openSearch() {
    setState(() => _searchOpen = true);
    _searchFocus.requestFocus();
  }

  void _closeSearch() {
    _searchFocus.unfocus();
    _searchDebounce?.cancel();
    _search.clear();
    setState(() {
      _searchOpen = false;
      _query = '';
      _hits = const [];
    });
  }

  void _onQuery(String text) {
    setState(() => _query = text.trim());
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 300), () async {
      final query = text.trim();
      final hits = query.isEmpty
          ? const <MessageRow>[]
          : await widget.chatService.searchMessages(query);
      // Closed, or typed past, while the store looked.
      if (!mounted || !_searchOpen || _query != query) return;
      setState(() => _hits = hits);
    });
  }

  AppBar _searchBar() {
    final onBar = Theme.of(context).appBarTheme.foregroundColor ??
        Theme.of(context).colorScheme.onSurface;
    return AppBar(
      leading: IconButton(
        icon: const Icon(Icons.arrow_back),
        tooltip: 'Back',
        onPressed: _closeSearch,
      ),
      titleSpacing: 0,
      title: TextField(
        controller: _search,
        focusNode: _searchFocus,
        textInputAction: TextInputAction.search,
        decoration: InputDecoration(
          hintText: 'Search…',
          filled: false,
          border: InputBorder.none,
          enabledBorder: InputBorder.none,
          focusedBorder: InputBorder.none,
          contentPadding: EdgeInsets.zero,
          isDense: true,
          hintStyle: TextStyle(color: onBar.withValues(alpha: 0.7)),
        ),
        style: TextStyle(color: onBar, fontSize: 18),
        cursorColor: onBar,
        onChanged: _onQuery,
      ),
    );
  }

  /// Chats whose name matches, then messages that do, newest first.
  Widget _searchResults(
    List<ChannelListEntry> channels,
    ChatColors chatColors,
    String? localUserId,
  ) {
    final q = _query.toLowerCase();
    if (q.isEmpty) return const SizedBox.shrink();
    final byId = {for (final c in channels) c.channelId: c};
    final named = [
      for (final c in channels)
        if (c.title.toLowerCase().contains(q)) c,
    ];
    // A card's body is a vCard / geo URI / iCalendar, not its words; and
    // hits from the query before last wait for this one's.
    final hits = [
      for (final m in _hits)
        if (byId.containsKey(m.channelId) &&
            !isRichType(m.contentType) &&
            (m.body ?? '').toLowerCase().contains(q))
          m,
    ];
    final scheme = Theme.of(context).colorScheme;
    if (named.isEmpty && hits.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(kSpaceXl),
        child: Text(
          "No results found for '$_query'",
          textAlign: TextAlign.center,
          style: TextStyle(color: scheme.onSurfaceVariant),
        ),
      );
    }
    Widget section(String label) => Padding(
          padding: const EdgeInsets.fromLTRB(
              kSpaceMd, kSpaceMd, kSpaceMd, kSpaceXs),
          child: Text(
            label,
            style: TextStyle(
              color: scheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
        );
    return ListView(
      children: [
        if (named.isNotEmpty) section('Chats'),
        for (final entry in named)
          ChannelTile(
            entry: entry,
            chatColors: chatColors,
            displayName: entry.title,
            senderPrefix: _senderPrefix(entry, localUserId),
            eventText: _eventText(entry, localUserId),
            onTap: () => _openChat(context, entry),
          ),
        if (hits.isNotEmpty) section('Messages'),
        for (final m in hits)
          _MessageHit(
            message: m,
            chat: byId[m.channelId]!,
            query: _query,
            prefix: m.authorUserId == localUserId
                ? 'You: '
                : byId[m.channelId]!.kind == 'group'
                    ? '${_senderLabels[m.authorUserId] ?? 'Unknown'}: '
                    : null,
            onTap: () =>
                _openChat(context, byId[m.channelId]!, at: m.messageId),
          ),
      ],
    );
  }

  Future<void> _readAll(List<ChannelListEntry> channels) async {
    for (final e in channels) {
      if (e.unreadCount > 0) await widget.chatService.markRead(e.channelId);
    }
  }

  /// "Vikram: " / "You: " in front of a group preview, so a group row
  /// is legible without reading the name (frame a1). DMs get no prefix
  /// — there is only one other person in the room.
  String? _senderPrefix(ChannelListEntry entry, String? localUserId) {
    if (entry.kind != 'group') return null;
    if (entry.lastMessageContentType == kGroupEventType) return null;
    final author = entry.lastMessageAuthor;
    if (author == null) return null;
    if (author == localUserId) return 'You: ';
    final label = _senderLabels[author];
    return label == null ? null : '$label: ';
  }

  /// A group whose latest line is "Asha added you" previews as that.
  String? _eventText(ChannelListEntry entry, String? localUserId) {
    if (entry.lastMessageContentType != kGroupEventType) return null;
    final event = GroupEvent.parse(entry.lastMessagePreview);
    if (event == null) return null;
    return groupEventText(
      event,
      actorUserId: entry.lastMessageAuthor ?? '',
      selfUserId: localUserId,
      nameOf: (id) => _senderLabels[id] ?? 'Unknown',
    );
  }

  AppBar _buildDefaultAppBar(
    BuildContext context,
    WsTransport? wsTransport,
    ChatColors chatColors,
    List<ChannelListEntry> channels,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final rest = AppServicesProvider.maybeOf(context)?.restTransport;
    return AppBar(
      title: StreamBuilder<TransportState>(
        stream: wsTransport?.state,
        initialData: wsTransport?.currentState ?? TransportState.connected,
        builder: (context, snapshot) {
          final state = snapshot.data ?? TransportState.disconnected;
          return Row(
            children: [
              AnimatedContainer(
                duration: const Duration(milliseconds: 300),
                width: 10,
                height: 10,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: _statusColor(state, chatColors),
                ),
              ),
              const SizedBox(width: kSpaceSm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(widget.config.packageInfo.appName),
                    if (state != TransportState.connected)
                      // the phone's network too: "Waiting for network…"
                      StreamBuilder<TransportState>(
                        stream: rest?.state,
                        builder: (context, _) => Text(
                          rest?.currentState == TransportState.disconnected
                              ? 'Waiting for network…'
                              : 'Connecting…',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.normal,
                            // On the app bar, so its foreground, not
                            // onSurface (dark on the green bar).
                            color: (Theme.of(context)
                                        .appBarTheme
                                        .foregroundColor ??
                                    scheme.onSurface)
                                .withValues(alpha: 0.8),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
      actions: [
        // WhatsApp's menu, plain text, less what we don't have
        // (communities, broadcasts, linked devices); your profile lives
        // inside Settings (decision 154).
        PopupMenuButton<String>(
          // M3 colours this icon onSurfaceVariant, not the app bar's
          // foreground, which left it dark on the green bar.
          iconColor: Theme.of(context).appBarTheme.foregroundColor,
          onSelected: (value) {
            if (value == 'read') {
              _readAll(channels);
              return;
            }
            Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => switch (value) {
                  'group' => GroupCreateScreen(
                      chatService: widget.chatService,
                      authService: widget.authService,
                    ),
                  'starred' => StarredMessagesScreen(
                      chatService: widget.chatService,
                      authService: widget.authService,
                    ),
                  'labels' => LabelsScreen(chatService: widget.chatService),
                  _ => SettingsScreen(
                      authService: widget.authService,
                      config: widget.config,
                      chatService: widget.chatService,
                    ),
                },
              ),
            );
          },
          itemBuilder: (_) => const [
            PopupMenuItem(value: 'group', child: Text('New group')),
            // WhatsApp's Lists: the one place labels are managed
            PopupMenuItem(value: 'labels', child: Text('Labels')),
            PopupMenuItem(value: 'starred', child: Text('Starred messages')),
            PopupMenuItem(value: 'read', child: Text('Read all')),
            PopupMenuItem(value: 'settings', child: Text('Settings')),
          ],
        ),
      ],
    );
  }

  static Color _statusColor(TransportState state, ChatColors colors) {
    switch (state) {
      case TransportState.connected:
        return colors.statusConnected;
      case TransportState.connecting:
        return colors.statusConnecting;
      case TransportState.disconnected:
        return colors.statusDisconnected;
    }
  }

  void _newChat(BuildContext context) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => NewChatScreen(
          chatService: widget.chatService,
          authService: widget.authService,
        ),
      ),
    );
  }

  /// [at]: open scrolled to that message (a search hit).
  void _openChat(BuildContext context, ChannelListEntry entry, {String? at}) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ChatScreen(
          channelId: entry.channelId,
          channelName: entry.title,
          channelKind: entry.kind,
          chatService: widget.chatService,
          authService: widget.authService,
          initialMessageId: at,
        ),
      ),
    );
  }
}

/// The chips over the chat list.
enum _ChatFilter {
  all('All'),
  unread('Unread'),
  groups('Groups');

  final String label;
  const _ChatFilter(this.label);

  bool keeps(ChannelListEntry e) => switch (this) {
        _ChatFilter.all => true,
        _ChatFilter.unread => e.unreadCount > 0,
        _ChatFilter.groups => e.kind == 'group',
      };
}

/// A message found by the home search: its chat and date, then the
/// words with the query picked out (WhatsApp).
class _MessageHit extends StatelessWidget {
  final MessageRow message;
  final ChannelListEntry chat;
  final String query;
  final String? prefix;
  final VoidCallback onTap;

  const _MessageHit({
    required this.message,
    required this.chat,
    required this.query,
    required this.prefix,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    var text = (message.body ?? '').replaceAll('\n', ' ');
    // Start near the hit so the ellipsis can't swallow it.
    // ponytail: by characters, not width; a phone fits ~40 per line.
    final at = text.toLowerCase().indexOf(query.toLowerCase());
    if (at > 24) text = '…${text.substring(at - 12)}';
    final mark = TextStyle(color: scheme.primary, fontWeight: FontWeight.w600);
    final lower = text.toLowerCase();
    final q = query.toLowerCase();
    final spans = <TextSpan>[];
    var from = 0;
    for (var i = lower.indexOf(q); i >= 0; i = lower.indexOf(q, from)) {
      spans
        ..add(TextSpan(text: text.substring(from, i)))
        ..add(TextSpan(text: text.substring(i, i + q.length), style: mark));
      from = i + q.length;
    }
    spans.add(TextSpan(text: text.substring(from)));
    return ListTile(
      title: Row(
        children: [
          Expanded(
            child: Text(
              chat.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: kSpaceSm),
          Text(
            ChannelTile.formatTime(context, message.displayTimestampMs),
            style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
          ),
        ],
      ),
      subtitle: Text.rich(
        TextSpan(children: [
          if (prefix != null) TextSpan(text: prefix),
          ...spans,
        ]),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: scheme.onSurfaceVariant),
      ),
      onTap: onTap,
    );
  }
}

class _EmptyChats extends StatelessWidget {
  const _EmptyChats();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(kSpaceXl),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              width: 96,
              height: 96,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: scheme.primaryContainer.withValues(alpha: 0.3),
              ),
              child: Icon(
                Icons.chat_bubble_outline_rounded,
                size: 48,
                color: scheme.primary,
              ),
            ),
            const SizedBox(height: kSpaceMd),
            Text(
              'No chats yet',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: kSpaceSm),
            Text(
              'Tap the button below to start a conversation.',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The chat list's avatar: WhatsApp's, a little bigger than a contact
/// row's.
const double kChatRowAvatar = 52;

/// One row of the chat list (frame a1). Public so widget tests can
/// pump a row on its own, and so the 3.1 split can reuse it verbatim.
class ChannelTile extends StatelessWidget {
  final ChannelListEntry entry;
  final ChatColors chatColors;
  final String displayName;
  final String? senderPrefix;

  /// The latest line is a group event, already worded; shown as is.
  final String? eventText;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  /// Picked in the chat list's selection mode: tinted, with a check on
  /// the avatar (WhatsApp).
  final bool selected;

  const ChannelTile({
    super.key,
    required this.entry,
    required this.chatColors,
    required this.displayName,
    this.senderPrefix,
    this.eventText,
    required this.onTap,
    this.onLongPress,
    this.selected = false,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final muted = entry.isMutedAt(DateTime.now().millisecondsSinceEpoch);
    final hasUnread = entry.unreadCount > 0;
    final avatar = Avator(
      text: displayName,
      // Seeded on the id, not the name: renaming a group must not
      // repaint its avatar.
      seed: entry.channelId,
      avatarUrl: entry.avatarUrl,
      isGroup: entry.kind == 'group',
      width: kChatRowAvatar,
      height: kChatRowAvatar,
    );
    // WhatsApp's second line, right-aligned under the time: muted, then
    // pinned, then the unread count.
    final indicators = [
      if (muted)
        Icon(
          Icons.notifications_off_outlined,
          size: 18,
          color: scheme.onSurfaceVariant,
          semanticLabel: 'Muted',
        ),
      if (entry.pinned)
        Icon(
          Icons.push_pin,
          size: 18,
          color: scheme.onSurfaceVariant,
          semanticLabel: 'Pinned',
        ),
      if (hasUnread)
        _UnreadBadge(
          count: entry.unreadCount,
          chatColors: chatColors,
          muted: muted,
        ),
    ];

    return ListTile(
      // The same tint as a selected message in the chat screen.
      tileColor: selected ? scheme.primary.withValues(alpha: 0.12) : null,
      leading: !selected
          ? ChatAvatarPeek(entry: entry, title: displayName, onMessage: onTap, child: avatar)
          : Stack(
              clipBehavior: Clip.none,
              children: [
                avatar,
                Positioned(
                  right: -2,
                  bottom: -2,
                  child: Container(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: scheme.primary,
                      border: Border.all(color: scheme.surface, width: 2),
                    ),
                    child: Icon(
                      Icons.check,
                      size: 14,
                      color: scheme.onPrimary,
                      semanticLabel: 'Selected',
                    ),
                  ),
                ),
              ],
            ),
      title: Text(
        displayName,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontWeight: hasUnread ? FontWeight.w600 : FontWeight.normal,
        ),
      ),
      subtitle: _subtitle(context, scheme, hasUnread),
      trailing: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            formatTime(context, entry.lastActivityMs),
            style: TextStyle(
              fontSize: 12,
              color: hasUnread && !muted
                  ? chatColors.unreadBadge
                  : scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: kSpaceXs),
          // Fixed height, even when empty, so the time sits on the same
          // line in every row whatever the second line holds.
          SizedBox(
            height: 24,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final (i, w) in indicators.indexed) ...[
                  if (i > 0) const SizedBox(width: kSpaceXs),
                  w,
                ],
              ],
            ),
          ),
        ],
      ),
      onTap: onTap,
      onLongPress: onLongPress,
    );
  }

  /// The preview line, or the failed-send indicator when an op
  /// targeting this channel has dead-lettered — a row can only say one
  /// thing, and "Not sent" outranks the last message.
  Widget _subtitle(
    BuildContext context,
    ColorScheme scheme,
    bool hasUnread,
  ) {
    if (entry.hasFailedOp) {
      return Row(
        children: [
          Icon(Icons.error_outline, size: 14, color: scheme.error),
          const SizedBox(width: kSpaceXs),
          Expanded(
            child: Text(
              'Not sent · tap to retry',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: scheme.error),
            ),
          ),
        ],
      );
    }

    final preview = entry.lastMessageTombstoned
        ? (entry.lastMessageContentType == kExpiredType
            ? '(message expired)'
            : '(message deleted)')
        : eventText ?? messagePreview(
            entry.lastMessagePreview ?? '',
            entry.lastMessageContentType,
            attachment: entry.lastMessageHasAttachment,
          );
    return Text.rich(
      TextSpan(
        children: [
          if (senderPrefix != null)
            TextSpan(
              text: senderPrefix,
              style: TextStyle(color: scheme.onSurfaceVariant),
            ),
          TextSpan(text: preview),
        ],
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontStyle:
            entry.lastMessageTombstoned ? FontStyle.italic : FontStyle.normal,
        color: hasUnread ? scheme.onSurface : scheme.onSurfaceVariant,
      ),
    );
  }

  /// Today's time, Yesterday, the weekday, then the date: the list's
  /// clock, shared with the search hits and the starred list.
  static String formatTime(BuildContext context, int ms) {
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final days = today.difference(DateTime(d.year, d.month, d.day)).inDays;
    // TimeOfDay follows the phone's 12/24-hour setting; DateFormat.jm()
    // only follows the locale.
    if (days == 0) return TimeOfDay.fromDateTime(d).format(context);
    if (days == 1) return 'Yesterday';
    if (days < 7) return DateFormat.E().format(d);
    if (d.year == now.year) return DateFormat.MMMd().format(d);
    return DateFormat.yMd().format(d);
  }
}

/// Filled when the chat alerts, outlined when it is muted — a muted
/// chat still counts, it just stops shouting.
class _UnreadBadge extends StatelessWidget {
  final int count;
  final ChatColors chatColors;
  final bool muted;

  const _UnreadBadge({
    required this.count,
    required this.chatColors,
    required this.muted,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: kSpaceSm,
        vertical: kSpaceXs,
      ),
      constraints: const BoxConstraints(minWidth: 24),
      decoration: BoxDecoration(
        color: muted ? Colors.transparent : chatColors.unreadBadge,
        border: muted ? Border.all(color: scheme.outline) : null,
        borderRadius: BorderRadius.circular(kRadiusFull),
      ),
      child: Text(
        '$count',
        textAlign: TextAlign.center,
        style: TextStyle(
          color: muted ? scheme.onSurfaceVariant : chatColors.unreadBadgeText,
          fontSize: 12,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
