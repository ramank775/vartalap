import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'auth_client.dart' show AuthClientException;
import 'auth_token_provider.dart';

/// media-ms presigned upload / download — V3_RELEASE_PLAN §4.2,
/// decisions 8, 22, 36. Three authenticated routes plus the plain
/// (already-signed) object-store PUT/GET:
///
///   GET  /v3.0/assets/upload/presigned_url?ext&category&size
///   PUT  <signed url>                     (content-type + length signed)
///   PUT  /v3.0/assets/{fileId}/status     {"status": true}
///   GET  /v3.0/assets/download/{fileId}/presigned_url
///
/// Separate from [AuthClient] because none of this is AUTH_CONTRACT and
/// none of it needs the session-management state that class carries —
/// only a bearer token, which [AuthTokenProvider] supplies.
class AssetClient {
  final Uri baseUrl;
  final AuthTokenProvider auth;
  final http.Client _client;
  final bool _ownsClient;

  /// media-ms rejects anything larger (decision 36).
  static const int maxUploadBytes = 25 * 1024 * 1024;

  AssetClient({
    required this.baseUrl,
    required this.auth,
    http.Client? httpClient,
  })  : _client = httpClient ?? http.Client(),
        _ownsClient = httpClient == null;

  void dispose() {
    if (_ownsClient) _client.close();
  }

  Map<String, String> _headers() {
    final key = auth.currentAccesskey;
    if (key == null) {
      throw StateError('AssetClient: no accesskey — not signed in');
    }
    return {
      'Authorization': 'Bearer $key',
      'Accept': 'application/json',
      ...attestationHeader(auth),
    };
  }

  /// Reserve a fileId and get the signed PUT url. [ext] is the bare
  /// extension (`png`, not `.png`) — the server maps it to the
  /// content-type it signs and returns, and [putBytes] must send that
  /// same type.
  Future<PresignedUpload> presignUpload({
    required String ext,
    required String category,
    required int size,
    String? md5,
  }) async {
    final uri = baseUrl.resolve('/v3.0/assets/upload/presigned_url').replace(
      queryParameters: {
        'ext': ext,
        'category': category,
        'size': '$size',
        if (md5 != null) 'md5': md5,
      },
    );
    final resp = await _client.get(uri, headers: _headers());
    _assertOk(resp, 'presignUpload');
    final json = jsonDecode(resp.body) as Map<String, dynamic>;
    return PresignedUpload(
      url: json['url'] as String? ?? '',
      fileId: json['fileId'] as String,
      contentType: json['contentType'] as String?,
      existing: json['existing'] == true,
    );
  }

  /// The signed PUT. No Authorization header — the signature is the
  /// authorization, and an extra bearer token can invalidate it on real
  /// object stores.
  /// [contentMd5] (base64): when the url signs one, the store refuses a
  /// body with any other MD5 (decision 190). [onProgress]: bytes handed
  /// to the socket so far, of all of them (SYNC_PROTOCOL §25.4).
  Future<void> putBytes({
    required String url,
    required List<int> bytes,
    required String contentType,
    String? contentMd5,
    void Function(int sent, int total)? onProgress,
  }) async {
    // Pulled a chunk at a time, so the count follows the socket.
    Stream<List<int>> chunks() async* {
      const size = 64 * 1024;
      for (var at = 0; at < bytes.length; at += size) {
        final end = at + size < bytes.length ? at + size : bytes.length;
        yield bytes.sublist(at, end);
        onProgress?.call(end, bytes.length);
      }
    }

    await _put(url, chunks(), bytes.length, contentType, contentMd5);
  }

  /// [putBytes] for a file on disk, read as the socket takes it: never
  /// whole in memory (a sealed attachment is sealed to a file first).
  Future<void> putFile({
    required String url,
    required String path,
    required String contentType,
    String? contentMd5,
    void Function(int sent, int total)? onProgress,
  }) async {
    final file = File(path);
    final total = await file.length();
    var sent = 0;
    final body = file.openRead().map((chunk) {
      sent += chunk.length;
      onProgress?.call(sent, total);
      return chunk;
    });
    await _put(url, body, total, contentType, contentMd5);
  }

  Future<void> _put(String url, Stream<List<int>> body, int length,
      String contentType, String? contentMd5) async {
    final request = http.StreamedRequest('PUT', Uri.parse(url))
      ..contentLength = length
      ..headers.addAll({
        'Content-Type': contentType,
        if (contentMd5 != null) 'Content-MD5': contentMd5,
      });
    // A read that fails midway fails the request, not the app.
    unawaited(request.sink
        .addStream(body)
        .catchError((Object e, StackTrace s) => request.sink.addError(e, s))
        .whenComplete(request.sink.close));
    final resp = await http.Response.fromStream(await _client.send(request));
    _assertOk(resp, 'putBytes');
  }

  /// Flip the record to "upload complete". Owner-scoped: 404 for
  /// anyone else, 400 if it was already marked.
  Future<void> markUploaded(String fileId) async {
    final resp = await _client.put(
      baseUrl.resolve('/v3.0/assets/$fileId/status'),
      headers: {..._headers(), 'Content-Type': 'application/json'},
      body: jsonEncode({'status': true}),
    );
    _assertOk(resp, 'markUploaded');
  }

  /// Any authenticated user holding the (unguessable) fileId may
  /// download — the id is the capability.
  Future<String> downloadUrl(String fileId) async {
    final resp = await _client.get(
      baseUrl.resolve('/v3.0/assets/download/$fileId/presigned_url'),
      headers: _headers(),
    );
    _assertOk(resp, 'downloadUrl');
    return (jsonDecode(resp.body) as Map<String, dynamic>)['url'] as String;
  }

  /// GET a signed download url. Unsigned on purpose, same reason as
  /// [putBytes].
  Future<Uint8List> download(String url) async {
    final resp = await _client.get(Uri.parse(url));
    _assertOk(resp, 'download');
    return resp.bodyBytes;
  }

  /// [download] into the file at [path], a piece at a time: never whole in
  /// memory. On disk (synced) once it returns; a part on failure.
  Future<void> downloadFile(String url, String path) async {
    final resp = await _client.send(http.Request('GET', Uri.parse(url)));
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      _assertOk(await http.Response.fromStream(resp), 'download');
    }
    final out = await File(path).open(mode: FileMode.write);
    try {
      await for (final chunk in resp.stream) {
        await out.writeFrom(chunk);
      }
      await out.flush();
    } finally {
      await out.close();
    }
  }

  void _assertOk(http.Response resp, String method) {
    if (resp.statusCode >= 200 && resp.statusCode < 300) return;
    String? code;
    try {
      final err = (jsonDecode(resp.body) as Map<String, dynamic>)['error'];
      if (err is Map<String, dynamic>) code = err['code'] as String?;
    } catch (_) {
      // Non-JSON body (object store XML, proxy HTML) — status stands.
    }
    throw AuthClientException(method, resp.statusCode, code, null);
  }
}

class PresignedUpload {
  final String url;
  final String fileId;

  /// The content-type signed into [url], which the PUT must send.
  /// Null from a server older than this field.
  final String? contentType;

  /// Decision 190: the server already holds these exact (encrypted)
  /// bytes as [fileId]; there is no [url] and nothing to upload.
  final bool existing;

  const PresignedUpload({
    required this.url,
    required this.fileId,
    this.contentType,
    this.existing = false,
  });
}
