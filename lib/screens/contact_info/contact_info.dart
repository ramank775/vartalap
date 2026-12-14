/// Contact info for another user — mockup frame g.
///
/// Name, handle, status, Message, Save contact, shared groups. Also
/// where a scanned profile QR or an opened `vartalap://u/` link lands
/// ([openUsernameLink]). **No phone row**: the
/// client never holds another user's number (AUTH_CONTRACT §2.5) and
/// the design is explicit that a number you do not hold must not appear
/// here.
library vartalap.screens.contact_info;

import 'package:flutter/material.dart';
import 'package:vartalap/screens/chat/chat.dart';
import 'package:vartalap/screens/chat_info/chat_info.dart' show InfoActions;
import 'package:vartalap/screens/labels/labels.dart';
import 'package:vartalap/services/auth_service.dart';
import 'package:vartalap/services/chat_service.dart';
import 'package:vartalap/theme/theme.dart';
import 'package:vartalap/utils/username_link.dart';
import 'package:vartalap/widgets/asset_image.dart';
import 'package:vartalap/widgets/avator.dart';
import 'package:vartalap/widgets/name_dialog.dart';
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_transport/vartalap_transport.dart';
import 'package:vartalap/services/tester_log.dart';

/// A scanned profile QR or an opened `vartalap://u/` link (decision
/// 152): look the handle up and show who it is.
Future<void> openUsernameLink(
  BuildContext context, {
  required String link,
  required ChatService chatService,
  required AuthService authService,
}) async {
  final messenger = ScaffoldMessenger.of(context);
  final navigator = Navigator.of(context);
  void say(String text) =>
      messenger.showSnackBar(SnackBar(content: Text(text)));
  final target = parseUsernameLink(link);
  if (target == null) return say('Not a Vartalap QR code');
  if (target.username == authService.username) {
    return say("That's your own QR code");
  }
  try {
    final contact =
        await chatService.findByUsername(target.username, key: target.key);
    await navigator.push(MaterialPageRoute<void>(
      builder: (_) => ContactInfoScreen(
        contact: contact,
        chatService: chatService,
        authService: authService,
      ),
    ));
  } on AuthClientException catch (e) {
    say(switch (e.errorCode) {
      'USERNAME_KEY_REQUIRED' => '@${target.username} uses a username key. '
          'Ask them for it, then find them from New chat.',
      'USER_NOT_FOUND' => 'No one on Vartalap has this code any more',
      _ => "Couldn't reach Vartalap. Try again.",
    });
  } catch (_) {
    say("Couldn't reach Vartalap. Try again.");
  }
}

class ContactInfoScreen extends StatefulWidget {
  final ContactRow contact;
  final ChatService chatService;
  final AuthService authService;

  const ContactInfoScreen({
    super.key,
    required this.contact,
    required this.chatService,
    required this.authService,
  });

  @override
  State<ContactInfoScreen> createState() => _ContactInfoScreenState();
}

class _ContactInfoScreenState extends State<ContactInfoScreen> {
  late Future<List<ChannelListEntry>> _sharedGroups;
  late ContactRow _contact = widget.contact;
  bool _opening = false;

  @override
  void initState() {
    super.initState();
    _sharedGroups = _loadSharedGroups();
  }

  /// Groups this contact and I are both in.
  ///
  /// ponytail: one membership query per group of mine. A person is in
  /// tens of groups, not thousands; make it a single JOIN in the store
  /// if that ever stops being true.
  Future<List<ChannelListEntry>> _loadSharedGroups() async {
    final me = widget.authService.currentUserId;
    if (me == null) return const [];
    final mine =
        await widget.chatService.fetchMemberChannels(userId: me, kind: 'group');
    final shared = <ChannelListEntry>[];
    for (final g in mine) {
      final members = await widget.chatService.fetchChannelMembers(g.channelId);
      if (members.any((m) => m.userId == _contact.userId)) {
        shared.add(g);
      }
    }
    return shared;
  }

  Future<void> _onMessage() async {
    final me = widget.authService.currentUserId;
    if (me == null || _opening) return;
    setState(() => _opening = true);
    try {
      final channelId = await widget.chatService.startDirectMessage(
        localUserId: me,
        peerUserId: _contact.userId,
        peerName: _contact.displayLabel,
      );
      if (!mounted) return;
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(
          builder: (_) => ChatScreen(
            channelId: channelId,
            channelName: _contact.displayLabel,
            channelKind: 'one_to_one',
            chatService: widget.chatService,
            authService: widget.authService,
          ),
        ),
      );
    } catch (e, st) {
      logFailure('Open chat', e, st);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not open the chat: $e')),
      );
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  /// Decision 153: a name kept in Vartalap, shown in place of @username.
  Future<void> _saveContact() async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => NameDialog(
        title: 'Save contact',
        initial: _contact.displayName ?? '',
        maxLength: 50,
        hint: 'Name',
      ),
    );
    if (name == null || name.isEmpty) return;
    await widget.chatService.saveContactName(_contact.userId, name);
    final saved = (await widget.chatService.discoverContacts())
        .where((c) => c.userId == _contact.userId)
        .firstOrNull;
    if (mounted && saved != null) setState(() => _contact = saved);
  }

  void _openGroup(ChannelListEntry entry) {
    Navigator.of(context).push(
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

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final contact = _contact;
    final label = contact.displayLabel;
    final photo = contact.avatarUrl;

    return Scaffold(
      appBar: AppBar(title: const Text('Contact info')),
      body: ListView(
        // Clear of the gesture bar on an edge-to-edge screen.
        padding: EdgeInsets.only(
            bottom: MediaQuery.paddingOf(context).bottom + kSpaceMd),
        children: [
          const SizedBox(height: kSpaceMd),
          Center(
            child: Column(
              children: [
                // WhatsApp: tap the photo to see it full screen.
                GestureDetector(
                  onTap: photo == null || photo.isEmpty
                      ? null
                      : () => showAssetViewer(context, uri: photo, title: label),
                  child: Avator(
                    text: label,
                    seed: personSeed(context, contact.userId),
                    avatarUrl: photo,
                    width: kAvatarHeader,
                    height: kAvatarHeader,
                  ),
                ),
                const SizedBox(height: kSpaceSm),
                Text(label, style: text.headlineSmall),
                // displayLabel falls back to "@username" when there is no
                // name; don't print the handle twice.
                if (contact.username != null && !label.startsWith('@'))
                  Text(
                    '@${contact.username}',
                    style: text.titleMedium?.copyWith(color: scheme.primary),
                  ),
                if (contact.tildeName != null)
                  Text(
                    contact.tildeName!,
                    style: text.bodyMedium
                        ?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                if (contact.statusText != null &&
                    contact.statusText!.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: kSpaceXs),
                    child: Text(
                      contact.statusText!,
                      style: text.bodyMedium
                          ?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: kSpaceMd),
          InfoActions(actions: [
            (Icons.chat_outlined, 'Message', _opening ? null : _onMessage),
            if (contact.contactBookName == null)
              (Icons.person_add_alt_1_outlined, 'Save', _saveContact),
          ]),
          const SizedBox(height: kSpaceSm),
          Center(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.lock_outline,
                    size: 14, color: scheme.onSurfaceVariant),
                const SizedBox(width: kSpaceXs),
                Text(
                  'Their number is not shown here',
                  style:
                      text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
          const SizedBox(height: kSpaceSm),
          const Divider(height: kSpaceSm, indent: 0),
          ContactLabelsTile(
              chatService: widget.chatService, userId: contact.userId),
          FutureBuilder<List<ChannelListEntry>>(
            future: _sharedGroups,
            builder: (context, snapshot) {
              final groups = snapshot.data ?? const <ChannelListEntry>[];
              if (groups.isEmpty) return const SizedBox.shrink();
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Full width: the theme's 72dp indent is for rows with
                  // an avatar, and this separates whole sections.
                  const Divider(height: kSpaceSm, indent: 0),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                        kSpaceMd, kSpaceSm, kSpaceMd, kSpaceXs),
                    child: Text(
                      groups.length == 1
                          ? '1 group in common'
                          : '${groups.length} groups in common',
                      style: text.titleSmall
                          ?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ),
                  for (final g in groups)
                    ListTile(
                      leading: Avator(
                        text: g.title,
                        seed: g.channelId,
                        avatarUrl: g.avatarUrl,
                        isGroup: true,
                        width: kAvatarSm,
                        height: kAvatarSm,
                      ),
                      title: Text(g.title),
                      onTap: () => _openGroup(g),
                    ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}
