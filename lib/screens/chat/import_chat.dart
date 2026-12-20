/// A chat exported from WhatsApp and shared to us (decision 342): what is
/// in it, whose chat it goes into and which of the two the user is, then
/// the import. Everything that can be told from the export is filled in.
library vartalap.screens.chat.import_chat;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:vartalap/screens/chat/chat.dart';
import 'package:vartalap/screens/chat/forward.dart';
import 'package:vartalap/services/auth_service.dart';
import 'package:vartalap/services/chat_service.dart';
import 'package:vartalap/services/tester_log.dart';
import 'package:vartalap/services/whatsapp_chat.dart';
import 'package:vartalap/services/whatsapp_import.dart';
import 'package:vartalap/theme/theme.dart';
import 'package:vartalap_transport/vartalap_transport.dart' show dmChannelId;

/// Pops true when the user would rather send the export as a file. An
/// import ends in the chat it went into.
class ImportChatScreen extends StatefulWidget {
  final WaExport export;
  final ChatService chatService;
  final AuthService authService;

  const ImportChatScreen({
    super.key,
    required this.export,
    required this.chatService,
    required this.authService,
  });

  @override
  State<ImportChatScreen> createState() => _ImportChatScreenState();
}

/// The answer to "Which one are you?" of someone who never wrote.
const _neither = '';

class _ImportChatScreenState extends State<ImportChatScreen> {
  late Future<WaChat?> _chat = _read();

  /// The name the user goes by in the export, or [_neither]; null until
  /// told.
  String? _me;

  /// Whose chat it goes into; null until picked.
  ({String userId, String name})? _peer;

  /// Set once the user said how the dates read.
  bool? _dayFirst;
  bool _importing = false;
  int _files = 0;

  Future<WaChat?> _read() async {
    final WaChat? chat;
    try {
      chat = await readWhatsAppChat(widget.export.textPath,
          dayFirst: _dayFirst);
    } catch (e, st) {
      logFailure('Read WhatsApp export', e, st);
      return null;
    }
    if (chat == null) {
      logFailure('Read WhatsApp export', 'no messages found');
      return null;
    }
    _files = {for (final m in chat.messages) m.file}.difference({null}).length;
    if (_me != null) return chat; // read again, for the dates only
    // "WhatsApp Chat with Asha.txt": the other one is the user.
    final authors = chat.authors;
    final named =
        authors.where((a) => widget.export.name.contains(a)).toList();
    if (named.length == 1 && authors.length == 2) {
      _me = authors.firstWhere((a) => a != named.single);
    }
    _peer = await _known(named.length == 1 ? named.single : null);
    return chat;
  }

  /// The one connected person called [name], as the phone's address book or
  /// they themselves have it; null for none or several.
  Future<({String userId, String name})?> _known(String? name) async {
    if (name == null) return null;
    final self = widget.authService.currentUserId;
    final connected = await widget.chatService.connectedUsers();
    final blocked = await widget.chatService.watchBlocked().first;
    final same = [
      for (final c in await widget.chatService.discoverContacts())
        if (c.userId != self &&
            (connected?.contains(c.userId) ?? true) &&
            !blocked.contains(c.userId) &&
            [c.contactBookName, c.displayName]
                .any((n) => n?.trim().toLowerCase() == name.toLowerCase()))
          (userId: c.userId, name: c.displayLabel),
    ];
    return same.length == 1 ? same.single : null;
  }

  Future<void> _pick() async {
    final self = widget.authService.currentUserId!;
    final picked = await Navigator.of(context).push<List<ForwardTarget>>(
      MaterialPageRoute(
        builder: (_) => ForwardScreen(
          chatService: widget.chatService,
          selfUserId: self,
          selfName: widget.authService.selfName,
          limit: 1,
          title: 'Import into…',
          onePerson: true,
        ),
      ),
    );
    if (picked == null || picked.isEmpty) return;
    final to = picked.single;
    final peer = (await widget.chatService.fetchChannelMembers(to.channelId))
        .where((m) => m.userId != self)
        .firstOrNull;
    if (!mounted || peer == null) return;
    setState(() => _peer = (userId: peer.userId, name: to.title));
  }

  Future<void> _import(WaChat chat) async {
    final navigator = Navigator.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final self = widget.authService.currentUserId!;
    final peer = _peer!;
    setState(() => _importing = true);
    final int added;
    try {
      added = await importWhatsAppChat(
        widget.chatService,
        chat,
        self: self,
        peer: peer.userId,
        peerName: peer.name,
        mine: _me == _neither ? null : _me,
      );
    } catch (e, st) {
      logFailure('Import WhatsApp chat', e, st);
      if (!mounted) return;
      setState(() => _importing = false);
      messenger.showSnackBar(SnackBar(
        content: Text(e is PlatformException && e.code == 'no_space'
            ? "There isn't enough space on this phone for the photos and "
                'files. Free some up, or export the chat without media.'
            : "Couldn't import the chat. Export it from WhatsApp again and "
                'share it to Vartalap.'),
      ));
      return;
    }
    if (!mounted) return;
    navigator.popUntil((route) => route.isFirst);
    navigator.push(MaterialPageRoute<void>(
      builder: (_) => ChatScreen(
        channelId: dmChannelId(self, peer.userId),
        channelName: peer.name,
        channelKind: 'dm',
        chatService: widget.chatService,
        authService: widget.authService,
      ),
    ));
    messenger.showSnackBar(SnackBar(
      content: Text(added == 0
          ? 'Nothing new: this chat was already imported'
          : 'Imported ${_count(added, 'message')}'),
    ));
  }

  static String _count(int n, String what) =>
      '${NumberFormat.decimalPattern().format(n)} $what${n == 1 ? '' : 's'}';

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: !_importing,
        child: Scaffold(
          appBar: AppBar(
            title: const Text('Import WhatsApp chat'),
            automaticallyImplyLeading: !_importing,
          ),
          body: SafeArea(
            top: false,
            child: FutureBuilder<WaChat?>(
              future: _chat,
              builder: (context, snap) {
                if (snap.connectionState != ConnectionState.done) {
                  return const Center(child: CircularProgressIndicator());
                }
                final chat = snap.data;
                if (_importing) return _progress(context);
                if (chat == null) {
                  return _cannot("Couldn't find a WhatsApp chat in this file.");
                }
                if (chat.authors.length > 2) {
                  return _cannot('This is a group chat. Only a chat with one '
                      'person can be imported for now.');
                }
                return _ask(context, chat);
              },
            ),
          ),
        ),
      );

  Widget _sendInstead() => TextButton(
        onPressed: () => Navigator.of(context).pop(true),
        child: const Text('Send it as a file instead'),
      );

  Widget _cannot(String why) => Center(
        child: Padding(
          padding: const EdgeInsets.all(kSpaceXl),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(why, textAlign: TextAlign.center),
              const SizedBox(height: kSpaceMd),
              _sendInstead(),
            ],
          ),
        ),
      );

  Widget _progress(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(kSpaceXl),
          child: ValueListenableBuilder<(int, int)>(
            valueListenable: unpacked,
            builder: (_, files, __) => Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                LinearProgressIndicator(
                    value: files.$1 == 0 ? null : files.$1 / files.$2),
                const SizedBox(height: kSpaceMd),
                Text(
                  files.$1 == 0 || files.$1 == files.$2
                      ? 'Importing…'
                      : 'Copying photos and files: ${files.$1} of ${files.$2}',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: kSpaceXs),
                const Text('Keep Vartalap open until this is done.',
                    textAlign: TextAlign.center),
              ],
            ),
          ),
        ),
      );

  Widget _ask(BuildContext context, WaChat chat) {
    final scheme = Theme.of(context).colorScheme;
    final day = DateFormat.yMMMMd();
    final authors = chat.authors;
    final first = chat.messages.first.at;
    final heading = Theme.of(context).textTheme.titleSmall;
    final left = chat.messages.where((m) => m.media).length;
    final peer = _peer;
    final ready = _me != null &&
        peer != null &&
        (chat.dayFirst != null || _dayFirst != null);

    Widget question(String text) => Padding(
          padding:
              const EdgeInsets.fromLTRB(kSpaceMd, kSpaceMd, kSpaceMd, 0),
          child: Text(text, style: heading),
        );

    final questions = ListView(
      children: [
        ListTile(
          leading: const Icon(Icons.forum_outlined),
          title: Text(_count(chat.messages.length, 'message')),
          subtitle: Text([
            '${day.format(first)} to ${day.format(chat.messages.last.at)}',
            if (_files > 0)
              _files == 1 ? '1 photo or file' : '${_count(_files, 'photo')} and files'
            else if (left > 0)
              'Its photos and files were left out. To bring them too, export '
                  'the chat again and pick Include media.',
          ].join('\n')),
        ),
        const Divider(height: 1, indent: 0, endIndent: 0),
        question('Whose chat does it go into?'),
        ListTile(
          leading: const Icon(Icons.person_outline),
          title: Text(peer?.name ?? 'Choose a person'),
          trailing: const Icon(Icons.chevron_right),
          onTap: _pick,
        ),
        question('Which one are you?'),
        RadioGroup<String>(
          groupValue: _me,
          onChanged: (v) => setState(() => _me = v),
          child: Column(
            children: [
              for (final a in authors)
                RadioListTile<String>(value: a, title: Text(a)),
              if (authors.length == 1)
                const RadioListTile<String>(
                    value: _neither, title: Text('I wrote nothing in it')),
            ],
          ),
        ),
        // Only when nothing in the chat tells 3 April from 4 March.
        if (chat.dayFirst == null) ...[
          question('When does this chat start?'),
          RadioGroup<bool>(
            groupValue: _dayFirst,
            onChanged: (v) => setState(() {
              _dayFirst = v;
              _chat = _read();
            }),
            child: Column(
              children: [
                for (final dayFirst in [true, false])
                  RadioListTile<bool>(
                    value: dayFirst,
                    title: Text(day.format((_dayFirst ?? true) == dayFirst
                        ? first
                        : DateTime(first.year, first.day, first.month))),
                  ),
              ],
            ),
          ),
        ],
        Padding(
          padding: const EdgeInsets.all(kSpaceMd),
          child: Text(
            'Only you will see these messages. They stay on this phone and '
            'are not backed up, so keep the WhatsApp file if you may need '
            'them again.',
            style: TextStyle(color: scheme.onSurfaceVariant),
          ),
        ),
      ],
    );
    // The buttons stay in sight, however much there is to ask.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(child: questions),
        Padding(
          padding: const EdgeInsets.fromLTRB(kSpaceMd, kSpaceSm, kSpaceMd, 0),
          child: FilledButton(
            onPressed: ready ? () => _import(chat) : null,
            child: const Text('Import'),
          ),
        ),
        _sendInstead(),
      ],
    );
  }
}

/// How to bring a chat over: the export starts in WhatsApp.
Future<void> showImportHelp(BuildContext context) => showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Import a WhatsApp chat'),
        content: const Text(
          '1. In WhatsApp, open the chat with one person.\n'
          '2. Tap ⋮, then More, then Export chat.\n'
          '3. Pick Include media to bring the photos and files too.\n'
          '4. Pick Vartalap.\n\n'
          'They need to be connected with you here first. If the chat has '
          'no Export chat, Advanced chat privacy is on for it in WhatsApp.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('OK'),
          ),
        ],
      ),
    );
