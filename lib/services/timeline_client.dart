/// The private timeline's REST API (decision 223, chat-server
/// docs/openapi.yaml "v3.0 > Timeline"): plain REST, not the sync wire,
/// not end-to-end encrypted. The phone names the audience as user ids it
/// resolved from its own labels; the server never sees a label.
library vartalap.services.timeline_client;

import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:vartalap_transport/vartalap_transport.dart';

class TimelinePhoto {
  /// A media-ms upload, category `timeline`; [AssetCache] resolves it.
  final String fileId;
  final int width;
  final int height;

  /// A video (decision 294): its length, and its first frame as an upload
  /// of its own ([thumb]), shown until it plays.
  final bool video;
  final int durationMs;
  final String? thumb;

  const TimelinePhoto(this.fileId,
      {this.width = 0,
      this.height = 0,
      this.video = false,
      this.durationMs = 0,
      this.thumb});

  factory TimelinePhoto.fromJson(Map<String, dynamic> j) => TimelinePhoto(
        j['fileId'] as String,
        width: j['width'] as int? ?? 0,
        height: j['height'] as int? ?? 0,
        video: j['video'] == true,
        durationMs: j['durationMs'] as int? ?? 0,
        thumb: j['thumb'] as String?,
      );

  Map<String, dynamic> toJson() => {
        'fileId': fileId,
        'width': width,
        'height': height,
        // a photo sends just these, as before
        if (video) ...{
          'video': true,
          'durationMs': durationMs,
          if (thumb != null) 'thumb': thumb,
        },
      };
}

class TimelinePost {
  final String postId;
  final String author;
  final String? text;
  final List<TimelinePhoto> photos;

  /// Server time, ms since epoch.
  final int createdAt;

  /// Someone else's post: our own reaction, if any.
  final String? myReaction;

  /// Our own post: who it went to. Null on someone else's.
  final List<String>? audience;

  /// Our own post: who reacted, oldest first. Nobody else gets these.
  final List<({String userId, String emoji})> reactions;

  /// A text post as composed: its background, 0xFFRRGGBB, and its font
  /// family (null: the default). Both null on a post made without them (an
  /// older app, or a server from before the style field).
  final int? color;
  final String? font;

  const TimelinePost({
    required this.postId,
    required this.author,
    this.text,
    this.photos = const [],
    required this.createdAt,
    this.myReaction,
    this.audience,
    this.reactions = const [],
    this.color,
    this.font,
  });

  bool get mine => audience != null;

  /// [reactions] as one line, as WhatsApp shows them under a message: the
  /// emojis, most given first (a tie: the first given first), and how many
  /// in all.
  ({List<String> emojis, int total}) get reactionSummary {
    final counts = <String, int>{};
    for (final r in reactions) {
      counts[r.emoji] = (counts[r.emoji] ?? 0) + 1;
    }
    final firstGiven = counts.keys.toList();
    final emojis = [...firstGiven]..sort((a, b) {
        final byCount = counts[b]!.compareTo(counts[a]!);
        return byCount != 0
            ? byCount
            : firstGiven.indexOf(a).compareTo(firstGiven.indexOf(b));
      });
    return (emojis: emojis, total: reactions.length);
  }

  factory TimelinePost.fromJson(Map<String, dynamic> j) {
    final style = j['style'] as Map<String, dynamic>?;
    final hex = style?['color'] as String?;
    final rgb = hex != null && hex.length == 7
        ? int.tryParse(hex.substring(1), radix: 16)
        : null;
    return TimelinePost(
      postId: j['postId'] as String,
      author: j['author'] as String,
      text: j['text'] as String?,
      photos: [
        for (final p in (j['photos'] as List? ?? const []))
          TimelinePhoto.fromJson(p as Map<String, dynamic>),
      ],
      createdAt: j['createdAt'] as int,
      myReaction: j['myReaction'] as String?,
      audience: (j['audience'] as List?)?.cast<String>(),
      reactions: [
        for (final r in (j['reactions'] as List? ?? const []))
          (
            userId: (r as Map<String, dynamic>)['userId'] as String,
            emoji: r['emoji'] as String,
          ),
      ],
      color: rgb == null ? null : 0xFF000000 | rgb,
      font: style?['font'] as String?,
    );
  }

  TimelinePost withMyReaction(String? emoji) => TimelinePost(
        postId: postId,
        author: author,
        text: text,
        photos: photos,
        createdAt: createdAt,
        myReaction: emoji,
        audience: audience,
        reactions: reactions,
        color: color,
        font: font,
      );
}

typedef TimelinePage = ({List<TimelinePost> posts, String? next});

/// Bearer-authenticated like [AssetClient], on the same http client (so
/// the app build header rides along). Errors are [AuthClientException].
class TimelineClient {
  final Uri baseUrl;
  final AuthTokenProvider auth;
  final http.Client client;

  TimelineClient({
    required this.baseUrl,
    required this.auth,
    required this.client,
  });

  Map<String, String> get _headers => {
        'Authorization': 'Bearer ${auth.currentAccesskey}',
        ...attestationHeader(auth),
        'Accept': 'application/json',
        'Content-Type': 'application/json',
      };

  Uri _uri(String path, [Map<String, String>? query]) =>
      baseUrl.resolve('/v3.0/timeline$path').replace(queryParameters: query);

  /// [color] (0xFFRRGGBB) and [font] go as the post's `style`.
  Future<TimelinePost> createPost({
    required String postId,
    String? text,
    List<TimelinePhoto> photos = const [],
    required List<String> audience,
    int? color,
    String? font,
  }) async {
    final style = {
      if (color != null)
        'color': '#${(color & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}',
      if (font != null) 'font': font,
    };
    Future<http.Response> send(bool withStyle) => client.post(_uri('/posts'),
        headers: _headers,
        body: jsonEncode({
          'postId': postId,
          'text': text,
          'photos': [for (final p in photos) p.toJson()],
          if (withStyle) 'style': style,
          'audience': audience,
        }));
    var resp = await send(style.isNotEmpty);
    // ponytail: a server from before the style field refuses it
    // (validation_failed, '"style" is not allowed'), so the post goes again
    // without it and shows in the default look. Drop once every server
    // takes it (chat-server, decision 288).
    if (resp.statusCode == 400 &&
        style.isNotEmpty &&
        resp.body.contains('style')) {
      resp = await send(false);
    }
    return TimelinePost.fromJson(_json(resp, 'createPost'));
  }

  /// Posts shared with us, newest first.
  Future<TimelinePage> feed({String? before, int limit = 50}) =>
      _page('/feed', before, limit);

  /// Our own posts, newest first, with who reacted.
  Future<TimelinePage> mine({String? before, int limit = 50}) =>
      _page('/posts/mine', before, limit);

  Future<TimelinePage> _page(String path, String? before, int limit) async {
    final resp = await client.get(
        _uri(path, {'limit': '$limit', if (before != null) 'before': before}),
        headers: _headers);
    final json = _json(resp, path);
    return (
      posts: [
        for (final p in json['posts'] as List)
          TimelinePost.fromJson(p as Map<String, dynamic>),
      ],
      next: json['next'] as String?,
    );
  }

  Future<void> deletePost(String postId) async {
    final resp = await client.delete(_uri('/posts/$postId'), headers: _headers);
    _check(resp, 'deletePost');
  }

  /// [emoji] null takes ours back.
  Future<void> react(String postId, String? emoji) async {
    final uri = _uri('/posts/$postId/reaction');
    final resp = emoji == null
        ? await client.delete(uri, headers: _headers)
        : await client.put(uri,
            headers: _headers, body: jsonEncode({'emoji': emoji}));
    _check(resp, 'react');
  }

  Map<String, dynamic> _json(http.Response resp, String method) {
    _check(resp, method);
    return jsonDecode(resp.body) as Map<String, dynamic>;
  }

  void _check(http.Response resp, String method) {
    if (resp.statusCode >= 200 && resp.statusCode < 300) return;
    String? code;
    try {
      code = ((jsonDecode(resp.body) as Map<String, dynamic>)['error']
          as Map<String, dynamic>)['code'] as String?;
    } catch (_) {
      // not our JSON envelope (a proxy page): the status stands
    }
    throw AuthClientException(method, resp.statusCode, code, null);
  }
}
