/// The private timeline (decision 223), the tab next to Chats: posts
/// shared with us and our own, newest first, no ranking, one post to the
/// screen and scrolled up to the next, like Instagram's (decision 288).
/// Loaded from the server when the tab opens (and on a pull down at the
/// first post); nothing is kept on the phone. Reactions go to the poster
/// alone (decision 224): the poster sees them added up on the post, and
/// who gave which on a tap; nobody else sees a count.
///
/// Full screen and dark, as Instagram's Reels (decision 293): the post runs
/// under the status bar, the bar floats over it; a photo sits on a blur of
/// itself and melts into it, a text post on a gradient of its colour; who
/// posted is bottom left, the reactions on a rail at the right, and a
/// double tap gives a heart.
library vartalap.screens.timeline;

import 'dart:io';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show SystemUiOverlayStyle;
import 'package:vartalap/screens/labels/labels.dart';
import 'package:vartalap/screens/timeline/post_composer.dart';
import 'package:vartalap/services/asset_cache.dart';
import 'package:vartalap/services/auth_service.dart';
import 'package:vartalap/services/chat_service.dart';
import 'package:vartalap/services/timeline_client.dart';
import 'package:vartalap/theme/theme.dart';
import 'package:vartalap/widgets/asset_image.dart';
import 'package:vartalap/widgets/avator.dart';
import 'package:vartalap_store/vartalap_store.dart';
import 'package:video_player/video_player.dart';
import 'package:vartalap/services/tester_log.dart';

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
    } catch (e, st) {
      logFailure('Timeline load', e, st);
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
    } catch (e, st) {
      logFailure('Timeline reaction', e, st);
      _toast(couldNot('send your reaction', e));
    }
  }

  Future<void> _delete(TimelinePost post) async {
    try {
      await widget.chatService.deletePost(post);
      setState(
          () => _posts = [..._posts!.where((p) => p.postId != post.postId)]);
    } catch (e, st) {
      logFailure('Timeline delete', e, st);
      _toast(couldNot('delete the post', e));
    }
  }

  @override
  Widget build(BuildContext context) {
    // Dark, so the sheets and the empty screen match the posts.
    return Theme(
      data: darkThemeData,
      child: Scaffold(
      backgroundColor: Colors.black,
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        foregroundColor: Colors.white,
        elevation: 0,
        scrolledUnderElevation: 0,
        systemOverlayStyle: SystemUiOverlayStyle.light,
        // A fade, not a bar: the post shows through.
        flexibleSpace: const DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Color(0x99000000), Color(0x00000000)],
            ),
          ),
        ),
        title: const Text('Timeline',
            style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700)),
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
    ),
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
      edgeOffset: MediaQuery.paddingOf(context).top + kToolbarHeight,
      child: posts.isEmpty
          // scrollable, so a pull down still refreshes
          ? ListView(children: const [
              SizedBox(height: 160),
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

  /// Where a double tap landed, for the heart that bursts there.
  Offset? _burst;
  int _bursts = 0;

  /// Bumped when a reaction changes, so its button pops.
  int _pops = 0;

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
    if (picked != null) _give(picked == current ? null : picked);
  }

  void _give(String? emoji) {
    setState(() => _pops++);
    widget.onReact(emoji);
  }

  /// Instagram's double tap: a heart bursts where the finger was, and the
  /// post gets one (never taken back by a double tap).
  void _doubleTap(Offset at) {
    setState(() {
      _burst = at;
      _bursts++;
    });
    if (_post.myReaction != '❤️') _give('❤️');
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
    final pad = MediaQuery.paddingOf(context);
    final top = pad.top + kToolbarHeight;
    return DefaultTextStyle.merge(
      style: const TextStyle(color: Colors.white, shadows: _soft),
      child: Stack(
        fit: StackFit.expand,
        children: [
          _hasPhotos
              ? _photos()
              : GestureDetector(
                  onDoubleTapDown:
                      widget.mine ? null : (d) => _burst = d.localPosition,
                  onDoubleTap: widget.mine ? null : () => _doubleTap(_burst!),
                  child: _words(top),
                ),
          // Fades top and bottom, so the bar, the name and the rail read
          // on any photo and the edges never stop flat.
          const IgnorePointer(child: _Scrims()),
          if (_post.photos.length > 1)
            Positioned(
                top: top + kSpaceXs,
                left: kSpaceMd,
                right: kSpaceMd,
                child: _progress()),
          Positioned(
            left: kSpaceMd,
            right: 84,
            bottom: kSpaceMd,
            child: _info(),
          ),
          Positioned(right: kSpaceSm, bottom: kSpaceMd, child: _rail()),
          if (_burst != null && _bursts > 0)
            Positioned(
              left: _burst!.dx - 60,
              top: _burst!.dy - 60,
              child: IgnorePointer(child: _Heart(key: ValueKey(_bursts))),
            ),
        ],
      ),
    );
  }

  /// Bottom left, as Reels: the poster in a ring, how long ago, the
  /// caption (two lines; a tap opens the rest), and on ours who saw it.
  Widget _info() {
    final caption = _hasPhotos ? _post.text : null;
    final n = _post.audience?.length ?? 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            _Ring(
              child: Avator(
                text: _poster,
                seed: personSeed(context, _post.author),
                avatarUrl:
                    widget.mine ? null : widget.people[_post.author]?.avatarUrl,
                width: 38,
                height: 38,
              ),
            ),
            const SizedBox(width: kSpaceSm + kSpaceXs),
            Flexible(
              child: Text(_poster,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 16, fontWeight: FontWeight.w700)),
            ),
            Text('  ·  ${postAge(_post.createdAt)}',
                style: const TextStyle(fontSize: 14, color: Colors.white70)),
          ],
        ),
        if (caption != null) ...[
          const SizedBox(height: kSpaceSm),
          _caption(caption),
        ],
        if (widget.mine) ...[
          const SizedBox(height: kSpaceXs),
          Text(n == 1 ? 'Shared with 1 person' : 'Shared with $n people',
              style: const TextStyle(fontSize: 13, color: Colors.white70)),
        ],
      ],
    );
  }

  /// As the composer drew it, on a gradient of its colour with a soft
  /// glow, its edges darker: the same size steps, font and line breaks.
  /// Too long for the screen, the letters get smaller (and past 14, the
  /// whole block) rather than scroll, so a swipe always goes on.
  Widget _words(double top) {
    // A post from before colours travelled shows in the composer's first.
    final base = Color(_post.color ?? kPostColors.first.$2.toARGB32());
    final hsl = HSLColor.fromColor(base);
    Color shade(double by) =>
        hsl.withLightness((hsl.lightness + by).clamp(0.0, 1.0)).toColor();
    final font = _post.font;
    final family = kPostFonts.any((f) => f.$2 == font) ? font : null;
    final text = _post.text ?? '';
    const side = kSpaceLg + kSpaceMd;
    // clear of the bar above and the name and rail below
    final clearTop = top + kSpaceLg;
    const clearBottom = 150.0;
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [shade(0.12), base, shade(-0.14)],
          stops: const [0, 0.5, 1],
        ),
      ),
      child: DecoratedBox(
        // light from the upper middle, falling off to the edges
        decoration: BoxDecoration(
          gradient: RadialGradient(
            center: const Alignment(0, -0.35),
            radius: 1.1,
            colors: [
              Colors.white.withValues(alpha: 0.14),
              Colors.transparent,
              Colors.black.withValues(alpha: 0.28),
            ],
            stops: const [0, 0.55, 1],
          ),
        ),
        child: LayoutBuilder(builder: (context, box) {
          final width = box.maxWidth - 2 * side;
          final room = box.maxHeight - clearTop - clearBottom;
          TextStyle style(double size) => TextStyle(
              fontSize: size,
              fontFamily: family,
              height: 1.25,
              fontWeight: FontWeight.w500);
          var size = postTextSize(text.length);
          while (size > 14) {
            final painter = TextPainter(
              text: TextSpan(
                  text: text,
                  style:
                      DefaultTextStyle.of(context).style.merge(style(size))),
              textAlign: TextAlign.center,
              textDirection: Directionality.of(context),
              textScaler: MediaQuery.textScalerOf(context),
            )..layout(maxWidth: width);
            final fits = painter.height <= room;
            painter.dispose();
            if (fits) break;
            size--;
          }
          return Padding(
            padding: EdgeInsets.only(top: clearTop, bottom: clearBottom),
            child: Center(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: SizedBox(
                  width: width,
                  child: Text(text,
                      textAlign: TextAlign.center, style: style(size)),
                ),
              ),
            ),
          );
        }),
      ),
    );
  }

  /// The whole photo, never cropped, on a blur of itself that fills the
  /// screen, its edges fading into it; a tap opens it to zoom. A video
  /// plays the same way, on a blur of its first frame.
  Widget _photos() => PageView(
        onPageChanged: (i) => setState(() => _photo = i),
        children: [
          for (final p in _post.photos)
            if (p.video)
              GestureDetector(
                onDoubleTapDown:
                    widget.mine ? null : (d) => _burst = d.localPosition,
                onDoubleTap: widget.mine ? null : () => _doubleTap(_burst!),
                child: _PostVideo(video: p),
              )
            else
            // The double tap here too: a photo's tap (open to zoom) would
            // win it otherwise.
            GestureDetector(
              onTap: () =>
                  showAssetViewer(context, uri: p.fileId, title: _poster),
              onDoubleTapDown:
                  widget.mine ? null : (d) => _burst = d.localPosition,
              onDoubleTap: widget.mine ? null : () => _doubleTap(_burst!),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  ImageFiltered(
                    imageFilter: ImageFilter.blur(
                        sigmaX: 36, sigmaY: 36, tileMode: TileMode.mirror),
                    child: AssetImageView(
                      uri: p.fileId,
                      placeholder: const ColoredBox(color: Colors.black),
                    ),
                  ),
                  const ColoredBox(color: Color(0x33000000)),
                  // Centred, so it is as big as the photo shows; its
                  // edges then melt into the blur instead of stopping in
                  // a hard line.
                  Center(
                    child: _feather(
                      Axis.vertical,
                      _feather(
                        Axis.horizontal,
                        AssetImageView(
                          uri: p.fileId,
                          fit: BoxFit.contain,
                          placeholder: const CircularProgressIndicator(
                              color: Colors.white54),
                          fallback: const AssetImagePlaceholder(
                              icon: Icons.broken_image_outlined,
                              tint: Colors.white),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      );

  /// [child] fading out at both ends along [axis].
  static Widget _feather(Axis axis, Widget child) => ShaderMask(
        blendMode: BlendMode.dstIn,
        shaderCallback: (r) => LinearGradient(
          begin: axis == Axis.vertical
              ? Alignment.topCenter
              : Alignment.centerLeft,
          end: axis == Axis.vertical
              ? Alignment.bottomCenter
              : Alignment.centerRight,
          colors: const [
            Color(0x00000000),
            Color(0xFF000000),
            Color(0xFF000000),
            Color(0x00000000),
          ],
          stops: const [0, 0.08, 0.92, 1],
        ).createShader(r),
        child: child,
      );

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
                style: const TextStyle(fontSize: 15, height: 1.3)),
          ),
        ),
      );

  /// Instagram's story bars: one per photo, lit up to the one shown.
  Widget _progress() => Row(
        children: [
          for (var i = 0; i < _post.photos.length; i++)
            Expanded(
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 200),
                height: 2.5,
                margin: const EdgeInsets.symmetric(horizontal: 2),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(2),
                  color: i <= _photo ? Colors.white : Colors.white38,
                ),
              ),
            ),
        ],
      );

  /// The right rail. Someone else's post: a heart (a tap gives or takes
  /// back ❤️) and the six faces. Ours: every reaction added up, "❤️😂 12"
  /// stacked (a tap lists who gave which), and delete.
  Widget _rail() {
    final current = _post.myReaction;
    if (widget.mine) {
      final (:emojis, :total) = _post.reactionSummary;
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (total > 0) ...[
            _RailButton(
              tooltip: 'Who reacted',
              label: '$total',
              onTap: _showReactions,
              // overlapping a little, as Instagram's stacked faces
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final e in emojis.take(3))
                    Align(
                      widthFactor: 0.7,
                      child: Text(e, style: const TextStyle(fontSize: 22)),
                    ),
                ],
              ),
            ),
            const SizedBox(height: kSpaceMd),
          ],
          _RailButton(
            tooltip: 'Delete post',
            label: 'Delete',
            onTap: _confirmDelete,
            child: const Icon(Icons.delete_outline, size: 30),
          ),
        ],
      );
    }
    final hearted = current == '❤️';
    final other = current != null && !hearted;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _RailButton(
          tooltip: hearted ? 'Remove like' : 'Like',
          label: 'Like',
          pop: hearted ? _pops : 0,
          onTap: () => _give(hearted ? null : '❤️'),
          child: Icon(hearted ? Icons.favorite : Icons.favorite_border,
              size: 32, color: hearted ? const Color(0xFFFF3B5C) : null),
        ),
        const SizedBox(height: kSpaceMd),
        _RailButton(
          tooltip: other ? 'Your reaction' : 'React',
          label: other ? 'Yours' : 'React',
          pop: other ? _pops : 0,
          onTap: _pickReaction,
          child: other
              ? Text(current, style: const TextStyle(fontSize: 28))
              : const Icon(Icons.add_reaction_outlined, size: 30),
        ),
      ],
    );
  }
}

/// A video in a post (decision 294), as Reels plays it: at once, on a
/// loop, without sound until a tap turns it on; its first frame (blurred
/// behind, sharp in front) until it is ready. Only the post on screen is
/// built, so leaving it stops it.
class _PostVideo extends StatefulWidget {
  final TimelinePhoto video;
  const _PostVideo({required this.video});

  @override
  State<_PostVideo> createState() => _PostVideoState();
}

class _PostVideoState extends State<_PostVideo> {
  VideoPlayerController? _player;
  bool _sound = false;

  /// It could not be had or would not play: say so, no spinner forever.
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _open();
  }

  Future<void> _open() async {
    final path = await AssetCache.instance?.file(widget.video.fileId);
    if (!mounted) return;
    if (path == null) return setState(() => _failed = true);
    final player = VideoPlayerController.file(File(path));
    try {
      await player.initialize();
      await player.setLooping(true);
      await player.setVolume(0);
      if (!mounted) return await player.dispose();
      await player.play();
      setState(() => _player = player);
    } catch (e, st) {
      logFailure('Timeline video play', e, st);
      await player.dispose();
      if (mounted) setState(() => _failed = true);
    }
  }

  @override
  void dispose() {
    _player?.dispose();
    super.dispose();
  }

  void _toggleSound() {
    final player = _player;
    if (player == null) return;
    setState(() => _sound = !_sound);
    player.setVolume(_sound ? 1 : 0);
  }

  @override
  Widget build(BuildContext context) {
    final thumb = widget.video.thumb;
    final player = _player;
    final frame = thumb == null
        ? const SizedBox.shrink()
        : AssetImageView(
            uri: thumb,
            fit: BoxFit.contain,
            placeholder: const SizedBox.shrink());
    return GestureDetector(
      onTap: _toggleSound,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (thumb != null)
            ImageFiltered(
              imageFilter: ImageFilter.blur(
                  sigmaX: 36, sigmaY: 36, tileMode: TileMode.mirror),
              child: AssetImageView(
                  uri: thumb,
                  placeholder: const ColoredBox(color: Colors.black)),
            )
          else
            const ColoredBox(color: Colors.black),
          const ColoredBox(color: Color(0x33000000)),
          Center(
            child: _PostPageState._feather(
              Axis.vertical,
              _PostPageState._feather(
                Axis.horizontal,
                player == null
                    ? frame
                    : AspectRatio(
                        aspectRatio: player.value.aspectRatio,
                        child: VideoPlayer(player),
                      ),
              ),
            ),
          ),
          if (player == null)
            Center(
              child: _failed
                  ? const Icon(Icons.videocam_off_outlined,
                      size: 48,
                      color: Colors.white70,
                      semanticLabel: "Couldn't play this video")
                  : const CircularProgressIndicator(color: Colors.white70),
            ),
          if (player != null)
            Positioned(
              right: kSpaceMd,
              top: MediaQuery.paddingOf(context).top + kToolbarHeight + 20,
              child: DecoratedBox(
                decoration: const BoxDecoration(
                    color: Colors.black38, shape: BoxShape.circle),
                child: Padding(
                  padding: const EdgeInsets.all(kSpaceSm),
                  child: Icon(
                    _sound ? Icons.volume_up : Icons.volume_off,
                    size: 20,
                    color: Colors.white,
                    semanticLabel: _sound ? 'Sound on' : 'Sound off',
                  ),
                ),
              ),
            ),
          if (player != null)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: VideoProgressIndicator(
                player,
                allowScrubbing: false,
                padding: EdgeInsets.zero,
                colors: const VideoProgressColors(
                  playedColor: Colors.white,
                  bufferedColor: Colors.white24,
                  backgroundColor: Colors.transparent,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// White text keeps a soft shadow, so it reads on any photo or colour.
const List<Shadow> _soft = [
  Shadow(color: Color(0x66000000), blurRadius: 8, offset: Offset(0, 1)),
];

/// How long ago, as Instagram says it: "now", "5m", "3h", "2d".
String postAge(int createdAtMs, {DateTime? now}) {
  final ago = (now ?? DateTime.now())
      .difference(DateTime.fromMillisecondsSinceEpoch(createdAtMs));
  if (ago.inMinutes < 1) return 'now';
  if (ago.inHours < 1) return '${ago.inMinutes}m';
  if (ago.inDays < 1) return '${ago.inHours}h';
  return '${ago.inDays}d';
}

/// Fades from the top and the bottom edge.
class _Scrims extends StatelessWidget {
  const _Scrims();

  @override
  Widget build(BuildContext context) => const Column(
        children: [
          SizedBox(
            height: 160,
            width: double.infinity,
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0x59000000), Color(0x00000000)],
                ),
              ),
            ),
          ),
          Spacer(),
          SizedBox(
            height: 280,
            width: double.infinity,
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.bottomCenter,
                  end: Alignment.topCenter,
                  colors: [Color(0x99000000), Color(0x00000000)],
                ),
              ),
            ),
          ),
        ],
      );
}

/// Instagram's story ring round the poster.
class _Ring extends StatelessWidget {
  final Widget child;
  const _Ring({required this.child});

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(2.5),
        decoration: const BoxDecoration(
          shape: BoxShape.circle,
          gradient: SweepGradient(colors: [
            Color(0xFFFEDA75),
            Color(0xFFFA7E1E),
            Color(0xFFD62976),
            Color(0xFF962FBF),
            Color(0xFF4F5BD5),
            Color(0xFFFEDA75),
          ]),
        ),
        child: Container(
          padding: const EdgeInsets.all(2),
          decoration:
              const BoxDecoration(shape: BoxShape.circle, color: Colors.black),
          child: child,
        ),
      );
}

/// A rail button: its glyph with a label under it. [pop] changing makes
/// it bounce once.
class _RailButton extends StatelessWidget {
  final String tooltip;
  final String label;
  final VoidCallback onTap;
  final Widget child;
  final int pop;

  const _RailButton({
    required this.tooltip,
    required this.label,
    required this.onTap,
    required this.child,
    this.pop = 0,
  });

  @override
  Widget build(BuildContext context) => Tooltip(
        message: tooltip,
        child: InkResponse(
          onTap: onTap,
          radius: 32,
          child: SizedBox(
            width: 64,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TweenAnimationBuilder<double>(
                  key: ValueKey(pop),
                  tween: Tween(begin: pop == 0 ? 1 : 1.4, end: 1),
                  duration: const Duration(milliseconds: 350),
                  curve: Curves.elasticOut,
                  builder: (_, scale, glyph) =>
                      Transform.scale(scale: scale, child: glyph),
                  child: IconTheme.merge(
                    data: const IconThemeData(
                        color: Colors.white, shadows: _soft),
                    child: child,
                  ),
                ),
                const SizedBox(height: 2),
                Text(label,
                    style: const TextStyle(
                        fontSize: 12, fontWeight: FontWeight.w600)),
              ],
            ),
          ),
        ),
      );
}

/// The heart a double tap leaves: it swells, holds and fades.
class _Heart extends StatelessWidget {
  const _Heart({super.key});

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
        tween: Tween(begin: 0, end: 1),
        duration: const Duration(milliseconds: 900),
        builder: (_, t, __) {
          final scale = t < 0.25
              ? Curves.easeOutBack.transform(t / 0.25) * 1.15
              : t < 0.4
                  ? 1.15 - 0.15 * ((t - 0.25) / 0.15)
                  : 1.0;
          final opacity = t < 0.7 ? 1.0 : 1 - (t - 0.7) / 0.3;
          return Opacity(
            opacity: opacity.clamp(0.0, 1.0),
            child: Transform.scale(
              scale: scale,
              child: const Icon(Icons.favorite,
                  size: 120,
                  color: Color(0xFFFF3B5C),
                  shadows: [Shadow(color: Color(0x66000000), blurRadius: 24)]),
            ),
          );
        },
      );
}
