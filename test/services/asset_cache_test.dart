/// The disk cache (decision 313): a sealed file is downloaded and opened a
/// piece at a time into the cache, never whole in memory; a changed one
/// never lands there; two asking at once share one download.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vartalap/services/asset_cache.dart';
import 'package:vartalap_crypto/vartalap_crypto.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('asset_cache');
    AssetCache.dirProvider = () async => dir;
  });

  tearDown(() => dir.deleteSync(recursive: true));

  /// A cache whose store holds [stored] as `f1`; [fetched] records each
  /// download from the store.
  AssetCache serving(Uint8List stored, List<String> fetched) => AssetCache(
        client: AssetClient(
          baseUrl: Uri.parse('https://api.invalid'),
          auth: AuthClient(baseUrl: Uri.parse('https://api.invalid'))
            ..restoreSession(accesskey: 'sk', userId: 'abcdef012'),
          httpClient: MockClient((req) async {
            if (req.url.path.endsWith('/presigned_url')) {
              return http.Response('{"url": "https://store.invalid/f1"}', 200);
            }
            fetched.add(req.url.path);
            return http.Response.bytes(stored, 200);
          }),
        ),
      );

  final video = Uint8List.fromList(List.generate(150000, (i) => i % 251));

  test('memory holds what was looked at last, up to its limit', () async {
    final cache = AssetCache(
      client: AssetClient(
        baseUrl: Uri.parse('https://api.invalid'),
        auth: AuthClient(baseUrl: Uri.parse('https://api.invalid')),
      ),
      memLimit: 25,
    );
    String photo(String name) =>
        (File('${dir.path}/$name')..writeAsBytesSync(List.filled(10, 1))).path;
    final [a, b, c] = [photo('a'), photo('b'), photo('c')];
    await cache.bytes(a);
    await cache.bytes(b);
    expect(cache.peek(a), isNotNull); // looked at again: b is now the oldest
    await cache.bytes(c);
    expect(cache.peek(b), isNull);
    expect(cache.peek(a), isNotNull);
    expect(cache.peek(c), isNotNull);
    expect(await cache.bytes(b), hasLength(10), reason: 'read again');
  });

  test('a sealed file lands in the cache opened; two asking share one '
      'download', () async {
    final (:key, :sealed) = sealAttachment(video);
    final fetched = <String>[];
    final cache = serving(sealed, fetched);
    final uri = attachmentUrl('f1', key);

    final paths = await Future.wait([cache.file(uri), cache.file(uri)]);

    expect(paths[0], paths[1]);
    expect(File(paths[0]!).readAsBytesSync(), video);
    expect(fetched, ['/f1']);
    expect(dir.listSync().map((e) => e.uri.pathSegments.last), ['f1'],
        reason: 'no part file left');
    expect(cache.peek(uri), isNull, reason: 'a video is not kept in memory');
    expect(await cache.file(uri), paths[0]);
    expect(fetched, ['/f1'], reason: 'the second time from disk');
  });

  test('a changed download never lands in the cache', () async {
    final (:key, :sealed) = sealAttachment(video);
    final cache = serving(Uint8List.fromList(sealed)..[70000] ^= 1, []);

    expect(await cache.file(attachmentUrl('f1', key)), isNull);
    expect(dir.listSync(), isEmpty);
  });
}
