/// Photos and videos into the gallery's Vartalap folder: their names, and
/// which arriving ones go (Settings › Chats › Media visibility).
library;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vartalap/services/asset_cache.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;

import '../fake_asset_cache.dart';

class _Cache extends FakeAssetCache {
  _Cache() : super({});

  @override
  Future<String?> file(String uri) async => '/opened/$uri';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const media = MethodChannel('vartalap/media');
  late List<String> saved;

  setUp(() {
    saved = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(media, (c) async {
      saved.add('${c.arguments['path']} as ${c.arguments['name']}');
      return true;
    });
  });

  pb.Attachment file(String url, String mime, [String name = '']) =>
      pb.Attachment(url: url, mimeType: mime, filename: name);

  test('a gallery name is IMG-/VID- and the upload id, a plain extension', () {
    expect(galleryName('6b13#a2V5', 'beach.JPEG', 'image/jpeg'),
        'IMG-VA-6b13.jpeg');
    expect(galleryName('6b13', '', 'video/mp4'), 'VID-VA-6b13.mp4');
    expect(galleryName('6b13', 'x.j/../../p', 'image/png'), 'IMG-VA-6b13.jpg',
        reason: "the sender's name never reaches the path");
    expect(galleryName('/data/own/IMG_1.jpg', 'IMG_1.jpg', 'image/jpeg'),
        matches(RegExp(r'^IMG-VA-\d+\.jpg$')));
  });

  test(
      "what arrives goes to the gallery, photos and videos only, not a timed "
      "or secure one's, and not once Media visibility is off", () async {
    SharedPreferences.setMockInitialValues({});
    final cache = _Cache();
    await showInGallery(
        cache,
        'c1',
        pb.ChatPayload(attachments: [
          file('f1#a2V5', 'image/jpeg', 'a.jpg'),
          file('f2', 'video/mp4', 'b.mp4'),
          file('f3', 'audio/mp4', 'note.m4a'),
          file('f4', 'application/pdf', 'c.pdf'),
        ]));
    expect(saved, [
      '/opened/f1#a2V5 as IMG-VA-f1.jpg',
      '/opened/f2 as VID-VA-f2.mp4',
    ]);

    saved.clear();
    await showInGallery(cache, 'c1',
        pb.ChatPayload(timerSec: 60, attachments: [file('f5', 'image/jpeg')]));
    await showInGallery(
        cache,
        'c1',
        pb.ChatPayload(
            secureBox: [1], attachments: [file('f6', 'image/jpeg')]));
    expect(saved, isEmpty);

    SharedPreferences.setMockInitialValues({kMediaVisibilityPrefKey: false});
    await showInGallery(
        cache, 'c1', pb.ChatPayload(attachments: [file('f7', 'image/jpeg')]));
    expect(saved, isEmpty);
  });

  test("a chat's own Media visibility wins over the app's", () async {
    final cache = _Cache();
    final photo = pb.ChatPayload(attachments: [file('f8', 'image/jpeg')]);
    SharedPreferences.setMockInitialValues({
      kMediaVisibilityPrefKey: false,
      chatMediaVisibilityKey('yes'): true,
      chatMediaVisibilityKey('no'): false,
    });
    await showInGallery(cache, 'no', photo);
    await showInGallery(cache, 'other', photo);
    expect(saved, isEmpty, reason: "No, and Default following Settings' no");
    await showInGallery(cache, 'yes', photo);
    expect(saved, ['/opened/f8 as IMG-VA-f8.jpg']);
  });
}
