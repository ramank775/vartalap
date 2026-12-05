/// The private timeline (decision 223), the tab next to Chats: posts
/// shared with us and our own, newest first, no ranking, one post to the
/// screen and scrolled up to the next, like Instagram's (decision 288).
/// Loaded from the server when the tab opens (and on a pull down at the
/// first post); nothing is kept on the phone. Reactions go to the poster
/// alone (decision 224): the poster sees them added up on the post, and
/// who gave which on a tap; nobody else sees a count.
library vartalap.screens.timeline;

import 'package:flutter/material.dart';
import 'package:vartalap/screens/chats/chats.dart' show ChannelTile;
import 'package:vartalap/screens/labels/labels.dart';
import 'package:vartalap/screens/timeline/post_composer.dart';
import 'package:vartalap/services/auth_service.dart';
import 'package:vartalap/services/chat_service.dart';
import 'package:vartalap/services/timeline_client.dart';
import 'package:vartalap/theme/theme.dart';
import 'package:vartalap/widgets/asset_image.dart';
import 'package:vartalap/widgets/avator.dart';
import 'package:vartalap_store/vartalap_store.dart';

/// The reactions on offer, WhatsApp's row.
const List<String> kPostReactions = ['❤️', '👍', '😂', '😮', '😢', '🙏'];

class TimelineScreen extends StatefulWidget {
  final ChatService chatService;
  final AuthService authService;

  const TimelineScreen({
    super.key,
    required this.chatService,
    required this.authService,
  });

  @override
  State<TimelineScreen> createState() => _TimelineScreenState();
}

class _TimelineScreenState extends State<TimelineScreen> {
  List<TimelinePost>? _posts;
  bool _failed = false;

  /// user_id → contact, for names and photos.
  Map<String, ContactRow> _people = const {};
  final _pages = PageController();

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final (posts, contacts) = await (
        widget.chatService.loadTimeline(),
        widget.chatService.discoverContacts(),
      ).wait;
      if (!mounted) return;
      setState(() {
        _posts = posts;
        _people = {for (final c in contacts) c.userId: c};
        _failed = false;
      });
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  Future<void> _compose({bool photo = false}) async {
    final posted = await Navigator.of(context).push(MaterialPageRoute<bool>(
      fullscreenDialog: true,
      builder: (_) =>
          PostComposerScreen(chatService: widget.chatService, photo: photo),
    ));
    if (posted != true) return;
    await _load();
    // Ours is the newest: show it, as Instagram does after sharing.
    if (_pages.hasClients) _pages.jumpToPage(0);
  }

  void _toast(String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  /// The server first; the card changes once it said yes.
  Future<void> _react(TimelinePost post, String? emoji) async {
    try {
      await widget.chatService.reactToPost(post, emoji);
      setState(() => _posts = [
            for (final p in _posts!)
              p.postId == post.postId ? p.withMyReaction(emoji) : p
          ]);
    } catch (_) {
      _toast("Couldn't send your reaction. Check your connection.");
    }
  }

  Future<void> _delete(TimelinePost post) async {
    try {
      await widget.chatService.deletePost(post);
      setState(
          () => _posts = [..._posts!.where((p) => p.postId != post.postId)]);
    } catch (_) {
      _toast("Couldn't delete the post. Check your connection.");
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Timeline'),
        // Up here, not floating over the post as WhatsApp's pair did: a
        // post fills the screen, its reactions bottom right.
        actions: [
          IconButton(
            icon: const Icon(Icons.edit_outlined),
            tooltip: 'Write a post',
            onPressed: _compose,
          ),
          IconButton(
            icon: const Icon(Icons.photo_camera_outlined),
            tooltip: 'Photo post',
            onPressed: () => _compose(photo: true),
          ),
          IconButton(
            icon: const Icon(Icons.label_outline),
            tooltip: 'Labels',
            onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => LabelsScreen(chatService: widget.chatService),
            )),
          ),
        ],
      ),
      body: _body(),
    );
  }

  Widget _body() {
    final posts = _posts;
    if (posts == null && _failed) {
      return _Message(
        icon: Icons.cloud_off_outlined,
        title: "Couldn't load the timeline",
        text: 'Check your connection.',
        action: FilledButton(onPressed: _load, child: const Text('Try again')),
      );
    }
    if (posts == null) return const Center(child: CircularProgressIndicator());
    final me = widget.authService.currentUserId;
    return RefreshIndicator(
      onRefresh: _load,
      child: posts.isEmpty
          // scrollable, so a pull down still refreshes
          ? ListView(children: const [
              SizedBox(height: 96),
              _Message(
                icon: Icons.dynamic_feed_outlined,
                title: 'No posts yet',
                text: 'Share a photo or a few words with family and friends. '
                    'Only the people you choose see it.',
              ),
            ])
          : PageView.builder(
              controller: _pages,
              scrollDirection: Axis.vertical,
              // a pull down at the first post still refreshes
              physics: const AlwaysScrollableScrollPhysics(),
              itemCount: posts.length,
              itemBuilder: (_, i) => PostPage(
                key: ValueKey(posts[i].postId),
                post: posts[i],
                mine: posts[i].author == me,
                people: _people,
                onReact: (emoji) => _react(posts[i], emoji),
                onDelete: () => _delete(posts[i]),
              ),
            ),
    );
  }
}

class _Message extends StatelessWidget {
  final IconData icon;
  final String title;
  final String text;
  final Widget? action;

  const _Message({
    required this.icon,
    required this.title,
    required this.text,
    this.action,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(kSpaceXl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 64, color: scheme.onSurfaceVariant),
            const SizedBox(height: kSpaceMd),
            Text(title, style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: kSpaceSm),
            Text(text,
                textAlign: TextAlign.center,
                style: TextStyle(color: scheme.onSurfaceVariant)),
            if (action != null) ...[
              const SizedBox(height: kSpaceMd),
              action!,
            ],
          ],
        ),
      ),
    );
  }
}

/// One post filling the screen. A text post is its words on its colour in
/// its font, as composed; a photo post its photos, swiped across, with the
/// caption. Who and when on top; the reactions bottom right: ours added up
/// (a tap lists who gave which), on someone else's our own.
class PostPage extends StatefulWidget {
  final TimelinePost post;
  final bool mine;
  final Map<String, ContactRow> people;
  final void Function(String? emoji) onReact;
  final VoidCallback onDelete;

  const PostPage({
    super.key,
    required this.post,
    required this.mine,
    required this.people,
    required this.onReact,
    required this.onDelete,
  });

  @override
  State<PostPage> createState() => _PostPageState();
}

class _PostPageState extends State<PostPage> {
  int _photo = 0;
  bool _captionOpen = false;

  TimelinePost get _post => widget.post;
  bool get _hasPhotos => _post.photos.isNotEmpty;

  String _name(String userId) =>
      widget.people[userId]?.displayLabel ?? 'Unknown';

  String get _poster => widget.mine ? 'You' : _name(_post.author);

  Future<void> _confirmDelete() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete this post?'),
        content: const Text('It is removed for everyone it was shared with.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok == true) widget.onDelete();
  }

  /// Someone else's: the six faces; ours again takes it back.
  Future<void> _pickReaction() async {
    final current = _post.myReaction;
    final picked = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) {
        final scheme = Theme.of(ctx).colorScheme;
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(kSpaceMd),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    for (final emoji in kPostReactions)
                      Material(
                        shape: const CircleBorder(),
                        color: emoji == current
                            ? scheme.primaryContainer
                            : Colors.transparent,
                        child: IconButton(
                          iconSize: 28,
                          tooltip:
                              emoji == current ? 'Remove reaction' : 'React',
                          icon:
                              Text(emoji, style: const TextStyle(fontSize: 26)),
                          onPressed: () => Navigator.of(ctx).pop(emoji),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: kSpaceSm),
                Text('Only $_poster sees your reaction',
                    style: TextStyle(
                        fontSize: 12, color: scheme.onSurfaceVariant)),
              ],
            ),
          ),
        );
      },
    );
    if (picked != null) widget.onReact(picked == current ? null : picked);
  }

  /// Ours: who reacted with what, the latest first.
  void _showReactions() {
    final total = _post.reactions.length;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding:
                  const EdgeInsets.fromLTRB(kSpaceMd, 0, kSpaceMd, kSpaceSm),
              child: Text(total == 1 ? '1 reaction' : '$total reactions',
                  style: Theme.of(ctx).textTheme.titleLarge),
            ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final r in _post.reactions.reversed)
                    ListTile(
                      leading: Avator(
                        text: _name(r.userId),
                        seed: personSeed(ctx, r.userId),
                        avatarUrl: widget.people[r.userId]?.avatarUrl,
                        width: kAvatarMd,
                        height: kAvatarMd,
                      ),
                      title: Text(_name(r.userId)),
                      trailing:
                          Text(r.emoji, style: const TextStyle(fontSize: 24)),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // A post from before colours travelled shows in the composer's first.
    final background = _hasPhotos
        ? Colors.black
        : Color(_post.color ?? kPostColors.first.$2.toARGB32());
    return ColoredBox(
      color: background,
      child: DefaultTextStyle.merge(
        style: const TextStyle(color: Colors.white),
        child: Stack(
          fit: StackFit.expand,
          children: [
            _hasPhotos ? _photos() : _words(),
            Align(alignment: Alignment.topCenter, child: _header()),
            Align(alignment: Alignment.bottomCenter, child: _footer()),
          ],
        ),
      ),
    );
  }

  /// Over a photo, a shade from the edge so white text reads.
  Widget _shade({required bool top, required Widget child}) => !_hasPhotos
      ? child
      : DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: top ? Alignment.topCenter : Alignment.bottomCenter,
              end: top ? Alignment.bottomCenter : Alignment.topCenter,
              colors: const [Colors.black54, Colors.transparent],
            ),
          ),
          child: child,
        );

  Widget _header() => _shade(
        top: true,
        child: Padding(
          // the delete button's own padding makes the right edge match
          padding:
              const EdgeInsets.fromLTRB(kSpaceMd, kSpaceMd, kSpaceXs, kSpaceLg),
          child: Row(
            children: [
              Avator(
                text: _poster,
                seed: personSeed(context, _post.author),
                avatarUrl:
                    widget.mine ? null : widget.people[_post.author]?.avatarUrl,
                width: kAvatarMd,
                height: kAvatarMd,
              ),
              const SizedBox(width: kSpaceMd),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(_poster,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w600)),
                    Text(ChannelTile.formatTime(context, _post.createdAt),
                        style: const TextStyle(color: Colors.white70)),
                  ],
                ),
              ),
              if (widget.mine)
                IconButton(
                  icon: const Icon(Icons.delete_outline),
                  color: Colors.white,
                  tooltip: 'Delete post',
                  onPressed: _confirmDelete,
                ),
            ],
          ),
        ),
      );

  /// As the composer drew it: the same size steps, font and line breaks
  /// (its field's padding is in the margin). Too long for the screen, the
  /// letters get smaller (and past 14, the whole block) rather than scroll,
  /// so a swipe always goes to the next post.
  Widget _words() {
    final font = _post.font;
    final family = kPostFonts.any((f) => f.$2 == font) ? font : null;
    final text = _post.text ?? '';
    const side = kSpaceLg + kSpaceMd;
    // clear of the name above and the reactions below
    const clear = kSpaceXxl + kSpaceLg;
    return LayoutBuilder(builder: (context, box) {
      final width = box.maxWidth - 2 * side;
      TextStyle style(double size) =>
          TextStyle(fontSize: size, fontFamily: family, height: 1.25);
      var size = postTextSize(text.length);
      while (size > 14) {
        final painter = TextPainter(
          text: TextSpan(
              text: text,
              style: DefaultTextStyle.of(context).style.merge(style(size))),
          textAlign: TextAlign.center,
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout(maxWidth: width);
        final fits = painter.height <= box.maxHeight - 2 * clear;
        painter.dispose();
        if (fits) break;
        size--;
      }
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: clear),
        child: Center(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: SizedBox(
              width: width,
              child:
                  Text(text, textAlign: TextAlign.center, style: style(size)),
            ),
          ),
        ),
      );
    });
  }

  /// The whole photo, never cropped, as WhatsApp's status shows it; a tap
  /// opens it to zoom.
  Widget _photos() => PageView(
        onPageChanged: (i) => setState(() => _photo = i),
        children: [
          for (final p in _post.photos)
            GestureDetector(
              onTap: () =>
                  showAssetViewer(context, uri: p.fileId, title: _poster),
              child: AssetImageView(
                uri: p.fileId,
                fit: BoxFit.contain,
                placeholder: const Center(
                    child: CircularProgressIndicator(color: Colors.white54)),
                fallback: const AssetImagePlaceholder(
                    icon: Icons.broken_image_outlined, tint: Colors.white),
              ),
            ),
        ],
      );

  Widget _footer() {
    final caption = _hasPhotos ? _post.text : null;
    final n = _post.audience?.length ?? 0;
    return _shade(
      top: false,
      child: Padding(
        padding:
            const EdgeInsets.fromLTRB(kSpaceMd, kSpaceLg, kSpaceMd, kSpaceMd),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_post.photos.length > 1) ...[
              _dots(),
              const SizedBox(height: kSpaceSm),
            ],
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (caption != null) _caption(caption),
                      if (widget.mine) ...[
                        if (caption != null) const SizedBox(height: kSpaceXs),
                        Text(
                            n == 1
                                ? 'Shared with 1 person'
                                : 'Shared with $n people',
                            style: const TextStyle(
                                fontSize: 13, color: Colors.white70)),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: kSpaceSm),
                widget.mine ? _summary() : _reactButton(),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// Two lines; a tap opens the rest.
  Widget _caption(String text) => GestureDetector(
        onTap: () => setState(() => _captionOpen = !_captionOpen),
        child: ConstrainedBox(
          constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * 0.4),
          child: SingleChildScrollView(
            child: Text(text,
                maxLines: _captionOpen ? null : 2,
                overflow: _captionOpen ? null : TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 15)),
          ),
        ),
      );

  Widget _dots() => Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          for (var i = 0; i < _post.photos.length; i++)
            Container(
              width: 6,
              height: 6,
              margin: const EdgeInsets.symmetric(horizontal: 3),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: i == _photo ? Colors.white : Colors.white38,
              ),
            ),
        ],
      );

  /// Ours: every reaction as one pill, "❤️😂 12"; nothing before the first.
  Widget _summary() {
    final (:emojis, :total) = _post.reactionSummary;
    if (total == 0) return const SizedBox.shrink();
    return Tooltip(
      message: 'Who reacted',
      child: Material(
        color: Colors.black26,
        shape: const StadiumBorder(),
        child: InkWell(
          customBorder: const StadiumBorder(),
          onTap: _showReactions,
          child: Padding(
            padding: const EdgeInsets.symmetric(
                horizontal: kSpaceSm + kSpaceXs, vertical: kSpaceSm),
            child: Text('${emojis.take(3).join()} $total',
                style: const TextStyle(fontSize: 16, color: Colors.white)),
          ),
        ),
      ),
    );
  }

  /// Someone else's: our reaction, or the button to give one.
  Widget _reactButton() {
    final current = _post.myReaction;
    return Material(
      color: Colors.black26,
      shape: const CircleBorder(),
      child: IconButton(
        iconSize: 28,
        tooltip: current == null ? 'React' : 'Your reaction',
        color: Colors.white,
        icon: current == null
            ? const Icon(Icons.add_reaction_outlined)
            : Text(current, style: const TextStyle(fontSize: 26)),
        onPressed: _pickReaction,
      ),
    );
  }
}
