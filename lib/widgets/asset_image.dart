/// Image widgets backed by [AssetCache].
///
/// Everything that shows a stored image — chat bubbles, the media grid,
/// avatars — goes through here so one fileId is presigned, downloaded
/// and cached once no matter how many widgets want it.
library vartalap.widgets.asset_image;

import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:vartalap/services/asset_cache.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;

/// An image identified by an `Attachment.url` / `avatarUrl` — a local
/// path, an http url, or a media-ms fileId (see [AssetCache]).
///
/// Shows [placeholder] while the bytes are in flight and [fallback]
/// (defaulting to [placeholder]) if they never arrive. Both are
/// ordinary widgets, so a caller that wants an avatar's initials behind
/// a loading photo just passes them.
class AssetImageView extends StatelessWidget {
  final String uri;
  final double? width;
  final double? height;
  final BoxFit fit;
  final Widget placeholder;
  final Widget? fallback;

  /// The box's width in logical pixels: decoded to that, not to the
  /// photo's own 2048 or 4096. A seventh of the memory and decode time,
  /// so the image cache keeps a whole chat's photos and scrolling back
  /// shows them at once instead of blank while they decode again. Null:
  /// full size (the viewer, which zooms).
  final double? decodeWidth;

  /// Injected by tests; defaults to the app-wide cache.
  final AssetCache? cache;

  const AssetImageView({
    super.key,
    required this.uri,
    required this.placeholder,
    this.fallback,
    this.width,
    this.height,
    this.fit = BoxFit.cover,
    this.decodeWidth,
    this.cache,
  });

  @override
  Widget build(BuildContext context) {
    final c = cache ?? AssetCache.instance;
    if (c == null || uri.isEmpty) return fallback ?? placeholder;
    // Bytes already in memory paint in this frame. Every rebuild (a chat
    // list emission, a keystroke in the composer) made a new future, so
    // the FutureBuilder showed the placeholder for a frame: avatars and
    // photos flickered.
    final hit = c.peek(uri);
    if (hit != null) return _image(context, hit);
    return FutureBuilder<Uint8List?>(
      future: c.bytes(uri),
      builder: (context, snap) {
        final bytes = snap.data;
        if (bytes != null) return _image(context, bytes);
        if (snap.connectionState != ConnectionState.done) return placeholder;
        return fallback ?? placeholder;
      },
    );
  }

  // The same bytes object every time, so Image.memory's provider key stays
  // equal and the decoded image comes from the cache.
  Widget _image(BuildContext context, Uint8List bytes) => Image.memory(
        bytes,
        width: width,
        height: height,
        fit: fit,
        cacheWidth: decodeCacheWidth(context, decodeWidth),
        gaplessPlayback: true,
        // The placeholder until the first frame is decoded: a bare Image
        // paints nothing meanwhile, a blank flash between the placeholder
        // (an avatar's initials, a photo's grey box) and the photo.
        frameBuilder: (_, child, frame, __) =>
            frame == null ? placeholder : child,
        errorBuilder: (_, __, ___) => fallback ?? placeholder,
      );
}

/// A photo's width in a chat bubble, which it is decoded to there.
const double kBubbleMediaWidth = 240;

/// [width] logical pixels in device pixels, for `cacheWidth`; null for
/// none (full size) or an unbounded width.
int? decodeCacheWidth(BuildContext context, double? width) =>
    width == null || !width.isFinite
        ? null
        : (width * MediaQuery.devicePixelRatioOf(context)).ceil();

/// Image bytes carried inside a message (a video's thumbnail, a link
/// preview's picture), keyed by [id] instead of by the bytes object.
/// Every rebuild reads the message's protobuf again, so the bytes are
/// equal but never identical: as a [MemoryImage] each rebuild was a new
/// image, decoded again and cached again, crowding the photos out.
class IdMemoryImage extends MemoryImage {
  final String id;
  const IdMemoryImage(this.id, super.bytes);

  @override
  bool operator ==(Object other) =>
      other is IdMemoryImage && other.id == id && other.scale == scale;

  @override
  int get hashCode => Object.hash(id, scale);
}

/// Neutral block behind an image that hasn't loaded, so a bubble or a
/// grid tile keeps its shape instead of collapsing.
class AssetImagePlaceholder extends StatelessWidget {
  final Color? tint;
  final IconData icon;
  const AssetImagePlaceholder({
    super.key,
    this.tint,
    this.icon = Icons.image_outlined,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = tint ?? scheme.onSurfaceVariant;
    return Container(
      alignment: Alignment.center,
      color: color.withValues(alpha: 0.08),
      child: Icon(icon, color: color.withValues(alpha: 0.6)),
    );
  }
}

/// A viewer's Save: [uri], a photo or video, into the phone's gallery.
class SaveMediaButton extends StatelessWidget {
  final String uri;
  final String name;
  final String mime;

  /// Injected by tests; defaults to the app-wide cache.
  final AssetCache? cache;

  const SaveMediaButton({
    super.key,
    required this.uri,
    required this.name,
    required this.mime,
    this.cache,
  });

  Future<void> _save(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    final c = cache ?? AssetCache.instance;
    if (c == null) return;
    final saved = await saveToGallery(c, uri: uri, name: name, mime: mime);
    if (saved == null) return;
    messenger.showSnackBar(SnackBar(
        content: Text(saved
            ? 'Saved to your gallery'
            : "Couldn't save the ${mime.startsWith('video/') ? 'video' : 'photo'}.")));
  }

  @override
  Widget build(BuildContext context) => IconButton(
        icon: const Icon(Icons.download_outlined),
        tooltip: 'Save to phone',
        onPressed: () => _save(context),
      );
}

/// Full-screen viewer — pinch to zoom, tap or back to dismiss. [save], a
/// photo sent in a chat, adds Save to phone. [onEdit] adds WhatsApp's
/// pencil (a photo of your own): it closes the viewer and runs.
void showAssetViewer(
  BuildContext context, {
  required String uri,
  String? title,
  AssetCache? cache,
  pb.Attachment? save,
  VoidCallback? onEdit,
}) {
  Navigator.of(context).push(
    MaterialPageRoute<void>(
      fullscreenDialog: true,
      builder: (_) => _AssetViewer(
          uri: uri, title: title, cache: cache, save: save, onEdit: onEdit),
    ),
  );
}

class _AssetViewer extends StatelessWidget {
  final String uri;
  final String? title;
  final AssetCache? cache;
  final pb.Attachment? save;
  final VoidCallback? onEdit;

  const _AssetViewer({
    required this.uri,
    this.title,
    this.cache,
    this.save,
    this.onEdit,
  });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: title == null ? null : Text(title!),
        actions: [
          if (save case final photo?)
            SaveMediaButton(
              uri: photo.url,
              name: photo.filename,
              mime: photo.mimeType,
              cache: cache,
            ),
          if (onEdit != null)
            IconButton(
              icon: const Icon(Icons.edit),
              tooltip: 'Change photo',
              onPressed: () {
                Navigator.of(context).pop();
                onEdit!();
              },
            ),
        ],
      ),
      body: GestureDetector(
        onTap: () => Navigator.of(context).pop(),
        child: Center(
          child: InteractiveViewer(
            maxScale: 5,
            child: AssetImageView(
              uri: uri,
              cache: cache,
              fit: BoxFit.contain,
              // The bubble's copy, decoded already, until the full size
              // is: a chat photo opens at once and sharpens.
              placeholder: AssetImageView(
                uri: uri,
                cache: cache,
                fit: BoxFit.contain,
                decodeWidth: kBubbleMediaWidth,
                placeholder: const Center(
                  child: CircularProgressIndicator(color: Colors.white),
                ),
              ),
              fallback: const Center(
                child: Icon(Icons.broken_image_outlined,
                    color: Colors.white54, size: 48),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
