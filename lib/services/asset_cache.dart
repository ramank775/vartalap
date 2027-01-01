/// Resolve an `Attachment.url` / `avatarUrl` to bytes, once.
///
/// Three shapes land here and all three are just "a string somebody
/// stored":
///   - an absolute local path — our own not-yet-uploaded file;
///   - an `http(s)://` url — a peer on some other server;
///   - a media-ms fileId — everything else, which needs a presigned
///     `GET` before it can be fetched.
///
/// Downloads are memoized in memory and on disk (app documents dir,
/// keyed by fileId), so scrolling a chat or opening "Media, links and
/// docs" twice costs nothing. Presigned urls expire, so only the bytes
/// are cached on disk; the url itself is re-signed on a cold read.
library vartalap.services.asset_cache;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart'
    show ValueNotifier, debugPrint, listEquals;
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vartalap/services/attachment_files.dart';
import 'package:vartalap_crypto/vartalap_crypto.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_transport/vartalap_transport.dart';

/// Extension → MIME for the handful of things a picker hands us.
/// `application/octet-stream` is a fine answer for everything else —
/// media-ms signs the type it derives from the extension either way.
String mimeForPath(String path) {
  final dot = path.lastIndexOf('.');
  final ext = dot < 0 ? '' : path.substring(dot + 1).toLowerCase();
  return switch (ext) {
    'jpg' || 'jpeg' => 'image/jpeg',
    'png' => 'image/png',
    'gif' => 'image/gif',
    'webp' => 'image/webp',
    'heic' => 'image/heic',
    'pdf' => 'application/pdf',
    'txt' => 'text/plain',
    'mp4' => 'video/mp4',
    'mov' => 'video/quicktime',
    'webm' => 'video/webm',
    '3gp' => 'video/3gpp',
    'mp3' => 'audio/mpeg',
    'm4a' => 'audio/mp4',
    'aac' => 'audio/aac',
    'ogg' || 'opus' => 'audio/ogg',
    'zip' => 'application/zip',
    _ => 'application/octet-stream',
  };
}

/// Bare extension without the dot (`png`), `bin` when there is none —
/// media-ms requires a non-empty `ext` on the presign call.
String extForPath(String path) {
  final dot = path.lastIndexOf('.');
  if (dot < 0 || dot == path.length - 1) return 'bin';
  return path.substring(dot + 1).toLowerCase();
}

class AssetCache {
  /// Installed by [ChatService] at construction. Widgets deep in the
  /// tree (avatars, bubbles) read it here rather than having it threaded
  /// through every constructor between them and `main.dart`.
  ///
  /// ponytail: a process-global because the cache is one per app and
  /// `AppServices` lives in main.dart, which this change must not
  /// touch. Move it into `AppServices` when that file is next open.
  static AssetCache? instance;

  /// Where the file cache lives. Overridable because
  /// `path_provider` has no platform channel under `flutter test`.
  static Future<Directory> Function() dirProvider = () async =>
      Directory('${(await getApplicationDocumentsDirectory()).path}/assets');

  /// Decision 342: where the files of chats imported into [userId]'s
  /// account are kept, a folder for each chat ([channelId]), so that they
  /// go with the chat or the account. Unlike a download, no one else has
  /// them.
  static Future<Directory> importedDir(String userId,
          [String? channelId]) async =>
      Directory([
        (await dirProvider()).path,
        'imported',
        userId,
        if (channelId != null) channelId,
      ].join('/'));

  /// Deletes [importedDir]; fine when nothing was imported.
  static Future<void> deleteImported(String userId, [String? channelId]) async {
    try {
      await (await importedDir(userId, channelId)).delete(recursive: true);
    } on FileSystemException {
      // nothing there
    }
  }

  final AssetClient client;

  /// How far each upload under way has got, 0 to 1, by the local path
  /// its bubble shows until it is up (SYNC_PROTOCOL §25.4).
  final ValueNotifier<Map<String, double>> uploads = ValueNotifier(const {});

  /// [AssetUploadTransport.onProgress]; null when [path] is done. Whole
  /// percents only, so a 25 MB file repaints its bubble 100 times, not 400.
  void reportUpload(String path, double? done) {
    final was = uploads.value[path];
    final same = done == null
        ? was == null
        : (done * 100).floor() == ((was ?? -1) * 100).floor();
    if (same) return;
    final next = {...uploads.value}..remove(path);
    uploads.value = done == null ? next : {...next, path: done};
  }

  /// Bytes in memory, the last used at the end: past [memLimit] the ones
  /// not looked at for longest go, and are read from disk when they are
  /// next. Scrolling an imported chat back through years of photos kept
  /// every one of them.
  final Map<String, Uint8List> _mem = {};
  int _memBytes = 0;
  final int memLimit;

  Uint8List _keep(String uri, Uint8List bytes) {
    _memBytes += bytes.length - (_mem.remove(uri)?.length ?? 0);
    _mem[uri] = bytes;
    while (_memBytes > memLimit && _mem.length > 1) {
      _memBytes -= _mem.remove(_mem.keys.first)!.length;
    }
    return bytes;
  }

  final Map<String, Future<Uint8List?>> _inflight = {};
  final Map<String, Future<String>> _fetching = {};
  Future<Directory>? _dir;

  AssetCache({required this.client, this.memLimit = 64 << 20});

  Future<Directory> get dir async =>
      _dir ??= dirProvider().then((d) async => d.create(recursive: true));

  /// Bytes for [uri], or null if they cannot be had (unknown fileId,
  /// deleted local file, no network). Never throws: every caller is a
  /// widget that must render something regardless.
  /// [uri]'s bytes if already in memory, without waiting a frame.
  Uint8List? peek(String uri) {
    final hit = _mem.remove(uri);
    if (hit != null) _mem[uri] = hit;
    return hit;
  }

  Future<Uint8List?> bytes(String uri) {
    if (uri.isEmpty) return Future.value(null);
    final cached = peek(uri);
    if (cached != null) return Future.value(cached);
    return _inflight[uri] ??= _load(uri).whenComplete(() {
      _inflight.remove(uri);
    });
  }

  Future<Uint8List?> _load(String uri) async {
    try {
      if (uri.startsWith('/')) {
        final f = File(uri);
        if (!await f.exists()) return null;
        return _keep(uri, await f.readAsBytes());
      }
      if (!uri.startsWith('http')) {
        // A fileId: on disk first (an image's bytes are wanted in memory)
        return _keep(uri, await File(await _fetch(uri)).readAsBytes());
      }
      return _keep(uri, await client.download(uri));
    } catch (_) {
      // Missing file, 404, expired signature, offline. The widget shows
      // its placeholder and a later rebuild retries.
      return null;
    }
  }

  /// A file holding [uri]'s bytes, opened, for a player that reads from
  /// disk (a video): our own local file, or the disk cache's copy, which
  /// this downloads first. Null when there are none to be had. Not kept in
  /// memory: a video is too big for that.
  ///
  /// ponytail: a peer's http url has no disk copy, so null; "Open with…"
  /// still opens it. Give it one when such videos turn up.
  Future<String?> file(String uri) async {
    if (uri.startsWith('/')) return await File(uri).exists() ? uri : null;
    if (uri.isEmpty || uri.startsWith('http')) return null;
    try {
      return await _fetch(uri);
    } catch (_) {
      return null; // as [bytes]: a later call retries
    }
  }

  /// The disk cache's file for a fileId [uri] (`#key` for an end-to-end
  /// encrypted one, decision 188): the opened bytes, by fileId. One not
  /// there yet is downloaded to a part file, opened file to file off the
  /// UI isolate and only then put in place: never whole in memory, and a
  /// cut-off or changed download never lands in the cache. One fetch per
  /// file however many ask.
  Future<String> _fetch(String uri) {
    final (:object, :key) = parseAttachmentUrl(uri);
    return _fetching[object] ??= () async {
      final f = File('${(await dir).path}/$object');
      if (await f.exists()) return f.path;
      final part = File('${f.path}.download');
      try {
        await client.downloadFile(await client.downloadUrl(object), part.path);
        if (key != null) {
          await _openOffThread(key, part.path, f.path);
        } else {
          await part.rename(f.path);
        }
        return f.path;
      } on Exception catch (e) {
        print('Attachment $object: fetch failed: $e');
        rethrow;
      } finally {
        if (await part.exists()) await part.delete();
      }
    }()
        // a block: `remove` answers this very future, and waiting on it
        // would never end
        .whenComplete(() {
      _fetching.remove(object);
    });
  }

  /// Copy a picked file out of the picker's temp dir, which the OS is
  /// free to sweep, into ours — the upload op may not run for hours.
  /// Returns the new absolute path.
  Future<String> importPicked(String sourcePath) async {
    final to = await durablePath(sourcePath.split('/').last);
    return (await File(sourcePath).copy(to)).path;
  }

  /// Where to keep a file named [name] until it is sent and after. A
  /// unique folder, not a name prefix: the basename is what the recipient
  /// sees as the file name.
  Future<String> durablePath(String name) async {
    final folder = await Directory(
      '${(await dir).path}/${DateTime.now().microsecondsSinceEpoch}',
    ).create();
    return '${folder.path}/$name';
  }

  /// Our own file at [path] is up as [uri]: keep it as this phone's copy of
  /// that. The server deletes its own 30 days after it was last sent, and
  /// only a photo looked at again since would have been downloaded by then.
  /// A link, so nothing is copied, and [path] stays for another chat the
  /// same file is still going to.
  Future<void> keepSent(String path, String uri) async {
    final root = (await dir).path;
    try {
      await Link('$root/${parseAttachmentUrl(uri).object}').create(
          path.startsWith('$root/') ? path.substring(root.length + 1) : path);
    } on FileSystemException {
      // there already, or it cannot be: downloaded when next looked at
    }
  }

  /// [keepSent] for files sent before it was done: of [sent], those this
  /// phone has no copy of by name, looked for among the files it once sent
  /// and told apart by what is in them. How many were found.
  Future<int> relinkSent(List<pb.Attachment> sent) async {
    final root = (await dir).path;
    final wanted = [
      for (final a in sent)
        if (parseAttachmentUrl(a.url) case (:final object, key: final key?)
            when !object.startsWith('/'))
          (
            object: object,
            key: key,
            name: a.filename,
            size: a.sizeBytes.toInt()
          ),
    ];
    return Isolate.run(() {
      final missing = [
        for (final w in wanted)
          if (!File('$root/${w.object}').existsSync()) w
      ];
      if (missing.isEmpty) return 0;
      var found = 0;
      // [durablePath]'s folders are named by the time
      for (final folder in Directory(root).listSync().whereType<Directory>()) {
        if (int.tryParse(folder.path.split('/').last) == null) continue;
        for (final f in folder.listSync().whereType<File>()) {
          final name = f.path.split('/').last;
          final size = f.lengthSync();
          final like = missing.where((w) => w.name == name && w.size == size);
          if (like.isEmpty) continue;
          final key = fileKey(f.path);
          for (final w in like.toList()) {
            if (!listEquals(w.key, key)) continue;
            Link('$root/${w.object}')
                .createSync(f.path.substring(root.length + 1));
            missing.remove(w);
            found++;
          }
        }
      }
      return found;
    });
  }

  /// Point [from] (a local path) at [to] (the fileId it uploaded to)
  /// without re-reading the bytes we already hold.
  void rekey(String from, String to) {
    final bytes = _mem[from];
    if (bytes != null) _keep(to, bytes);
  }
}

/// [openSealedFile] off the UI isolate. Top level, so the
/// closure the isolate is sent holds these three values and nothing of a
/// caller's (a cache's pending futures cannot be sent).
Future<void> _openOffThread(Uint8List key, String from, String to) =>
    Isolate.run(() => openSealedFile(key, from, to));

const _media = MethodChannel('vartalap/media');

/// A picked photo made ready to send (decision 130, SYNC_PROTOCOL §25.4):
/// a JPEG about 2048 px on its long side at quality 85, or with [hd] up to
/// 4096 at 92; turned upright and with its EXIF (location too) left out.
/// Kept in [cache]'s durable folder. Null when the phone cannot make one
/// (it will not decode, no platform side): send the picked file.
/// [edit]: the user's crop and turns. [maxSide] overrides the size (an
/// avatar's).
Future<({String path, int width, int height})?> preparePhoto(
    AssetCache cache, String picked,
    {bool hd = false, PhotoEdit? edit, int? maxSide}) async {
  final name = picked.split('/').last;
  final dot = name.lastIndexOf('.');
  final base = dot > 0 ? name.substring(0, dot) : name;
  final out = await cache.durablePath('$base.jpg');
  try {
    final size = await _media.invokeListMethod<int>('photo', {
      'path': picked,
      'out': out,
      'maxSide': maxSide ?? (hd ? 4096 : 2048),
      'quality': hd ? 92 : 85,
      if (edit != null) ...{
        'turns': edit.turns,
        'crop': [
          edit.crop.left,
          edit.crop.top,
          edit.crop.right,
          edit.crop.bottom,
        ],
      },
    });
    if (size != null && size.length == 2) {
      return (path: out, width: size[0], height: size[1]);
    }
  } on Exception catch (e) {
    if (e is PlatformException) debugPrint('Photo prep failed: ${e.message}');
    // Sent as picked.
  }
  return null;
}

/// A photo's edit before sending: [turns] quarter turns clockwise, then
/// [crop], the kept part as fractions (0-1) of the turned photo.
typedef PhotoEdit = ({int turns, Rect crop});

/// The most of a video that is sent: the upload limit, less a tenth for
/// the cut starting at the key frame before the chosen start.
final int kVideoFitBytes =
    ((AssetClient.maxUploadBytes - sealedAttachmentOverhead) * 0.9).floor();

/// [video] from [startMs] to [endMs] (a part that fits the upload limit)
/// as a new MP4 in [cache]'s durable folder, or null when the phone
/// cannot cut it. It starts at the key frame before [startMs].
Future<String?> trimVideo(
    AssetCache cache, String video, int startMs, int endMs) async {
  final name = video.split('/').last;
  final dot = name.lastIndexOf('.');
  final out = await cache
      .durablePath('${dot > 0 ? name.substring(0, dot) : name}-cut.mp4');
  try {
    final size = await _media.invokeMethod<int>('trimVideo',
        {'path': video, 'out': out, 'startMs': startMs, 'endMs': endMs});
    if (size != null && size > 0) return out;
  } on Exception catch (e) {
    if (e is PlatformException) debugPrint('Video cut failed: ${e.message}');
    // left as picked
  }
  final file = File(out);
  if (await file.exists()) await file.delete();
  return null;
}

/// A video is sent smaller (WhatsApp's way): H.264 at most this many
/// pixels on its long side, ...
const kVideoMaxSide = 1280;

/// ... at the bitrate that fits it in [kVideoFitBytes], kept between these
/// (bits a second); one too long even at the lowest is cut to what fits.
const kVideoMaxBitrate = 4000000;
const kVideoMinBitrate = 1500000;

/// What a video's sound is taken to need: it is copied as it is, and
/// phones record it at 128-256 kbps.
const kVideoAudioBitrate = 192000;

/// Room for the encoder going over the bitrate it was asked for.
const kVideoBitrateMargin = 0.9;

/// The bitrate [lengthMs] of video is compressed at.
int videoBitrate(int lengthMs) => lengthMs <= 0
    ? kVideoMaxBitrate
    : (kVideoFitBytes * 8000 * kVideoBitrateMargin / lengthMs -
            kVideoAudioBitrate)
        .floor()
        .clamp(kVideoMinBitrate, kVideoMaxBitrate);

/// About how big [lengthMs] of video compressed at [bitrate] comes out.
int videoBytes(int bitrate, int lengthMs) =>
    (bitrate + kVideoAudioBitrate) * lengthMs ~/ 8000;

/// The longest a compressed video can be: what fits at [kVideoMinBitrate].
final int kVideoLongestMs = (kVideoFitBytes *
        8000 *
        kVideoBitrateMargin /
        (kVideoMinBitrate + kVideoAudioBitrate))
    .floor();

/// Whether a video of [size] bytes, [durationMs] long, [width] x [height]
/// is sent as it is: it fits, and it is no bigger than [kVideoMaxSide]
/// nor heavier than [kVideoMaxBitrate], or compressing would not make it
/// smaller (a 1080p one at 3 Mbps). One of unknown length is.
bool sendVideoAsIs(int size, int durationMs, int width, int height) {
  if (size > kVideoFitBytes) return false;
  if (durationMs <= 0) return true;
  return (width <= kVideoMaxSide &&
          height <= kVideoMaxSide &&
          size * 8000 / durationMs <= kVideoMaxBitrate) ||
      size <= videoBytes(videoBitrate(durationMs), durationMs);
}

/// [video] from [startMs] to [endMs] compressed at [bitrate] (MediaPrep.kt)
/// as a new MP4 in [cache]'s durable folder, or null when the phone cannot.
Future<String?> compressVideo(AssetCache cache, String video,
    {int startMs = 0, required int endMs, required int bitrate}) async {
  final name = video.split('/').last;
  final dot = name.lastIndexOf('.');
  final out = await cache
      .durablePath('${dot > 0 ? name.substring(0, dot) : name}-small.mp4');
  try {
    final size = await _media.invokeMethod<int>('compressVideo', {
      'path': video,
      'out': out,
      'startMs': startMs,
      'endMs': endMs,
      'maxSide': kVideoMaxSide,
      'bitrate': bitrate,
    });
    if (size != null && size > 0) return out;
  } on Exception catch (e) {
    if (e is PlatformException) {
      debugPrint('Video compression failed: ${e.message}');
    }
  }
  final file = File(out);
  if (await file.exists()) await file.delete();
  return null;
}

/// [video] made ready to send: compressed unless [sendVideoAsIs], to
/// [trim] (start and end, ms) or, when too long, the longest part that
/// fits. When the phone cannot compress it, it is cut as before (decision
/// 290): to [trim] and to what fits as it is. The new file, or null to
/// send [video] as it is. Logs one line, starting with [what], when it
/// does anything.
Future<String?> videoToSend(AssetCache cache, String video,
    {(int, int)? trim, String what = 'Video'}) async {
  final size = await File(video).length();
  final info = await videoThumbnail(video);
  final length = info?.durationMs ?? 0;
  final (width, height) = (info?.width ?? 0, info?.height ?? 0);
  String mbps(int bytes, int ms) =>
      ms <= 0 ? '? Mbps' : '${(bytes * 8 / ms / 1000).toStringAsFixed(1)} Mbps';
  void log(String outcome) => print('$what: a video of ${size >> 10} KB, '
      '${width}x$height, ${mbps(size, length)}, $length ms: $outcome');

  final asIs = sendVideoAsIs(size, length, width, height);
  if (length <= 0) {
    if (!asIs) log('its length could not be read');
    return null;
  }
  final (start, end) =
      trim ?? (0, asIs || length < kVideoLongestMs ? length : kVideoLongestMs);
  var outcome = '';
  if (!asIs) {
    final watch = Stopwatch()..start();
    final out = await compressVideo(cache, video,
        startMs: start, endMs: end, bitrate: videoBitrate(end - start));
    // Read back as the bubble will, and under the limit, or it does not go.
    final done = out == null ? null : await videoThumbnail(out);
    final bytes = out == null ? 0 : await File(out).length();
    if (done != null &&
        done.durationMs > 0 &&
        bytes + sealedAttachmentOverhead <= AssetClient.maxUploadBytes) {
      log('compressed to ${bytes >> 10} KB, ${done.width}x${done.height}, '
          '${mbps(bytes, done.durationMs)}, ${done.durationMs} ms '
          'in ${watch.elapsedMilliseconds} ms');
      return out;
    }
    if (out != null) await File(out).delete();
    outcome = 'could not be compressed; ';
  }
  final fits =
      size <= kVideoFitBytes ? length : length * kVideoFitBytes ~/ size;
  final cutEnd = end < start + fits ? end : start + fits;
  if (start == 0 && cutEnd >= length) {
    if (outcome.isNotEmpty) log('${outcome}sent as it is');
    return null;
  }
  final cut = await trimVideo(cache, video, start, cutEnd);
  log(cut == null
      ? '${outcome}it could not be cut'
      : '${outcome}cut to ${cutEnd - start} ms, '
          '${await File(cut).length() >> 10} KB');
  return cut;
}

/// A sent video's thumbnail (SYNC_PROTOCOL §25.4): its first frame as a
/// small JPEG, and the video's upright size and length. Null when the
/// phone cannot read it.
Future<({Uint8List jpeg, int width, int height, int durationMs})?>
    videoThumbnail(String video) async {
  final out = File('$video.thumb.jpg');
  try {
    final info = await _media.invokeMapMethod<String, int>(
        'videoThumbnail', {'path': video, 'out': out.path});
    if (info == null || !await out.exists()) return null;
    return (
      jpeg: await out.readAsBytes(),
      width: info['width'] ?? 0,
      height: info['height'] ?? 0,
      durationMs: info['durationMs'] ?? 0,
    );
  } on Exception catch (e) {
    if (e is PlatformException) {
      debugPrint('Video thumbnail failed: ${e.message}');
    }
    return null;
  } finally {
    if (await out.exists()) await out.delete();
  }
}

/// The sender chose [name]: keep a bare basename so it cannot climb
/// out of the folder we write it into.
String safeFileName(String name) {
  final base = name.split(RegExp(r'[/\\]')).last;
  return (base.isEmpty || base == '.' || base == '..') ? 'attachment' : base;
}

/// The name a photo or video gets in the gallery's Vartalap folder:
/// WhatsApp's IMG-/VID-, then the upload's id, so one saved twice (as it
/// came, then Save to phone) stays one file. [filename] (the sender's)
/// gives only the extension, and only a plain one.
String galleryName(String uri, String filename, String mime) {
  final video = mime.startsWith('video/');
  final ext = filename.contains('.') ? extForPath(filename) : '';
  final id = uri.startsWith('/') || uri.startsWith('http')
      ? '${DateTime.now().microsecondsSinceEpoch}'
      : parseAttachmentUrl(uri).object;
  final plain = RegExp(r'^[a-z0-9]{1,5}$').hasMatch(ext);
  return '${video ? 'VID' : 'IMG'}-VA-$id.'
      '${plain ? ext : video ? 'mp4' : 'jpg'}';
}

/// [uri], a photo or video, into the gallery's Vartalap folder
/// (MediaPrep.kt). Null where there is none (not Android).
Future<bool?> _intoGallery(
    AssetCache cache, String uri, String filename, String mime) async {
  final path = await cache.file(uri);
  if (path == null) return false;
  try {
    return await _media.invokeMethod<bool>('saveToGallery',
            {'path': path, 'name': galleryName(uri, filename, mime)}) ??
        false;
  } on MissingPluginException {
    return null;
  } on PlatformException catch (e) {
    // one that fails leaves the rest of the chat's media to go on
    debugPrint('Save to gallery failed: ${e.message}');
    return false;
  }
}

/// Save to phone: a photo or video into the gallery's Vartalap folder;
/// off Android, the system "Save to…" picker. False when it could not be
/// saved, null when the user backed out of the picker.
Future<bool?> saveToGallery(
  AssetCache cache, {
  required String uri,
  required String name,
  required String mime,
}) async {
  try {
    final saved = await _intoGallery(cache, uri, name, mime);
    if (saved != null) return saved;
    final path = (await cache.file(uri))!;
    final picked = await FilePicker.saveFile(
        fileName: safeFileName(name),
        bytes: await File(path).readAsBytes(),
        mimeType: mime);
    return picked == null ? null : true;
  } catch (_) {
    return false;
  }
}

/// Settings › Chats › Media visibility, WhatsApp's: photos and videos
/// people send go to the gallery as they come. On unless turned off.
const kMediaVisibilityPrefKey = 'media_visibility';

/// A chat's own Media visibility (chat info), over the app's: true or
/// false; unset follows Settings.
String chatMediaVisibilityKey(String channelId) =>
    '$kMediaVisibilityPrefKey.$channelId';

Future<void> _galleryQueue = Future.value();

/// A message someone sent in [channelId] ([InboundReceiver.peerMessage]):
/// unless that chat's Media visibility, or else the app's, says no, its
/// photos and videos are downloaded and put in the gallery's Vartalap
/// folder, one at a time (a video sits whole in memory on its way). Not a
/// timed or secure message's: its sender meant it not to stay.
///
/// ponytail: one try, as it comes; one that fails (the download, a push
/// wake cut short) waits for Save to phone. Retry when that shows up.
Future<void> showInGallery(
    AssetCache cache, String channelId, pb.ChatPayload chat) {
  if (chat.timerSec != 0 || chat.secureBox.isNotEmpty) return _galleryQueue;
  final media = chat.attachments.where((a) =>
      a.mimeType.startsWith('image/') || a.mimeType.startsWith('video/'));
  if (media.isEmpty) return _galleryQueue;
  return _galleryQueue = _galleryQueue.then((_) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final on = prefs.getBool(chatMediaVisibilityKey(channelId)) ??
          prefs.getBool(kMediaVisibilityPrefKey) ??
          true;
      if (!on) return;
      for (final a in media) {
        await _intoGallery(cache, a.url, a.filename, a.mimeType);
      }
    } catch (_) {
      // no network, no room: it stays in the chat
    }
  });
}

/// Fetch an attachment and hand it to whatever installed app opens
/// [mime]; when none does, offer the system "Save to…" picker instead.
/// False if the bytes could not be had or the hand-off failed.
Future<bool> openAttachment(
  AssetCache cache, {
  required String uri,
  required String name,
  required String mime,
}) async {
  try {
    final safe = safeFileName(name);
    final dir = await Directory(
      '${(await getTemporaryDirectory()).path}/open',
    ).create(recursive: true);
    final to = '${dir.path}/$safe';
    // the cached file copied under its name, never read into memory; a
    // peer's http url has no disk copy, so its bytes
    final cached = await cache.file(uri);
    final File file;
    if (cached != null) {
      file = await File(cached).copy(to);
    } else {
      final bytes = await cache.bytes(uri);
      if (bytes == null) return false;
      file = await File(to).writeAsBytes(bytes);
    }
    final opened = await const MethodChannel('vartalap/files')
        .invokeMethod<bool>('open', {
      'path': file.path,
      'mime': mime.isEmpty ? '*/*' : mime,
    });
    if (opened != true) {
      // the picker takes bytes: read only when no app opens it
      await FilePicker.saveFile(fileName: safe, bytes: await file.readAsBytes(), mimeType: mime.isEmpty ? 'application/octet-stream' : mime);
    }
    return true;
  } catch (_) {
    return false;
  }
}
