import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

import 'e2ee.dart';

/// Decisions 188 and 190: an attachment is encrypted on the sending phone,
/// convergently: its key is a hash of the file and its nonce a hash of the
/// key, so the same file always seals to the same bytes and the server
/// stores it once. The object holds version, nonce, ChaCha20-Poly1305
/// ciphertext and tag; the key travels in the `#fragment` of
/// `Attachment.url`, which only exists inside the encrypted message.
/// The owner accepted the cost: someone holding a file can tell whether
/// the server has it, and see who fetches it (decision 190).
const int sealedAttachmentOverhead = 1 + 12 + 16;

Uint8List _sha256(String tag, Uint8List data) {
  final digest = SHA256Digest()..update(utf8.encode(tag), 0, tag.length);
  digest.update(data, 0, data.length);
  final out = Uint8List(32);
  digest.doFinal(out, 0);
  return out;
}

/// The key, and the sealed bytes, for [plain], in memory. The app seals
/// files with [sealAttachmentFile]; this is the same format in one piece.
({Uint8List key, Uint8List sealed}) sealAttachment(Uint8List plain) {
  final key = _sha256('vartalap media key v2', plain);
  final nonce = _sha256('vartalap media nonce v2', key).sublist(0, 12);
  return (
    key: key,
    sealed: Uint8List.fromList(
        [2, ...nonce, ...chaCha20Poly1305(true, key, nonce, Uint8List(0), plain)]),
  );
}

/// Throws when [sealed] was not made with [key] or was changed. Version 1
/// (a random key, before decision 190) opens the same way.
Uint8List openSealedAttachment(Uint8List key, Uint8List sealed) {
  if (sealed.length < sealedAttachmentOverhead ||
      (sealed[0] != 1 && sealed[0] != 2)) {
    throw const FormatException('Not an encrypted attachment');
  }
  return chaCha20Poly1305(
      false, key, sealed.sublist(1, 13), Uint8List(0), sealed.sublist(13));
}

const int _chunk = 1 << 16;

ChaCha20Poly1305 _cipher(bool encrypt, Uint8List key, Uint8List nonce) =>
    ChaCha20Poly1305(ChaCha7539Engine(), Poly1305())
      ..init(encrypt, AEADParameters(KeyParameter(key), 128, nonce, Uint8List(0)));

void _eachChunk(RandomAccessFile file, Uint8List buf, void Function(int) use) {
  for (var n = file.readIntoSync(buf); n > 0; n = file.readIntoSync(buf)) {
    use(n);
  }
}

Uint8List _keyOf(RandomAccessFile plain, Uint8List buf) {
  final key = Uint8List(32);
  final hash = SHA256Digest();
  final tag = utf8.encode('vartalap media key v2');
  hash.update(tag, 0, tag.length);
  _eachChunk(plain, buf, (n) => hash.update(buf, 0, n));
  hash.doFinal(key, 0);
  return key;
}

/// The key the file at [plain] is sealed with: the same for the same bytes,
/// so it tells whether a file is the one a message names. Synchronous.
Uint8List attachmentFileKey(String plain) {
  final source = File(plain).openSync();
  try {
    return _keyOf(source, Uint8List(_chunk));
  } finally {
    source.closeSync();
  }
}

/// [sealAttachment] for the file at [plain], a piece at a time, never whole
/// in memory: read once for its key (a hash of it), once to seal it into
/// [out]. The same bytes as [sealAttachment]; their MD5 (decision 190)
/// comes back with the key. Synchronous: run it in an isolate. On failure
/// [out] is gone.
({Uint8List key, Uint8List md5}) sealAttachmentFile(String plain, String out) {
  final buf = Uint8List(_chunk);
  final digest = Uint8List(16);
  final source = File(plain).openSync();
  final sink = File(out).openSync(mode: FileMode.write);
  final Uint8List key;
  try {
    key = _keyOf(source, buf);
    final nonce = _sha256('vartalap media nonce v2', key).sublist(0, 12);
    final cipher = _cipher(true, key, nonce);
    final md5 = MD5Digest();
    final sealed = Uint8List(_chunk + 128);
    void write(Uint8List bytes, int n) {
      sink.writeFromSync(bytes, 0, n);
      md5.update(bytes, 0, n);
    }

    write(Uint8List.fromList([2, ...nonce]), 13);
    source.setPositionSync(0);
    _eachChunk(source, buf,
        (n) => write(sealed, cipher.processBytes(buf, 0, n, sealed, 0)));
    write(sealed, cipher.doFinal(sealed, 0));
    sink.flushSync();
    md5.doFinal(digest, 0);
  } catch (_) {
    sink.closeSync();
    source.closeSync();
    File(out).deleteSync();
    rethrow;
  }
  sink.closeSync();
  source.closeSync();
  return (key: key, md5: digest);
}

/// [openSealedAttachment] for the file at [sealed], a piece at a time,
/// never whole in memory. [out] appears only once the whole file checked
/// out (its tag is at the end); throws, leaving no [out], when it was not
/// made with [key] or was changed. Synchronous: run it in an isolate.
void openSealedAttachmentFile(Uint8List key, String sealed, String out) {
  final source = File(sealed).openSync();
  final part = File('$out.part');
  final sink = part.openSync(mode: FileMode.write);
  try {
    final head = Uint8List(13);
    if (source.lengthSync() < sealedAttachmentOverhead ||
        source.readIntoSync(head) != 13 ||
        (head[0] != 1 && head[0] != 2)) {
      throw const FormatException('Not an encrypted attachment');
    }
    final cipher = _cipher(false, key, head.sublist(1));
    final buf = Uint8List(_chunk);
    final plain = Uint8List(_chunk + 128);
    _eachChunk(source, buf,
        (n) => sink.writeFromSync(plain, 0, cipher.processBytes(buf, 0, n, plain, 0)));
    try {
      sink.writeFromSync(plain, 0, cipher.doFinal(plain, 0));
    } on ArgumentError catch (e) {
      throw InvalidCipherTextException('$e');
    }
    sink.flushSync();
  } catch (_) {
    sink.closeSync();
    source.closeSync();
    part.deleteSync();
    rethrow;
  }
  sink.closeSync();
  source.closeSync();
  part.renameSync(out);
}

String attachmentUrl(String fileId, Uint8List key) =>
    '$fileId#${base64Url.encode(key)}';

/// The object to fetch and, for an encrypted attachment, its key.
({String object, Uint8List? key}) parseAttachmentUrl(String url) {
  final hash = url.indexOf('#');
  if (hash < 0) return (object: url, key: null);
  return (
    object: url.substring(0, hash),
    key: base64Url.decode(url.substring(hash + 1)),
  );
}
