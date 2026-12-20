/// ChatBackup.kt on a real Android: a backup written, read back and
/// restored, and the ways one can be wrong. Needs no server.
///
///   flutter test integration_test/backup_test.dart -d emulator-5554 \
///     --flavor devFoss
library vartalap.backup_test;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

const channel = MethodChannel('vartalap/backup');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  setUp(() async {
    dir = await (await getTemporaryDirectory()).createTemp('backup_test');
    addTearDown(() => dir.delete(recursive: true));
  });

  Future<String> scrypt(String password, String salt, int n, int r, int p) async =>
      (await channel.invokeMethod<Uint8List>('scrypt', {
        'password': utf8.encode(password),
        'salt': utf8.encode(salt),
        'n': n,
        'r': r,
        'p': p,
        'length': 64,
      }))!
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();

  testWidgets("scrypt's test vectors (RFC 7914 §12)", (_) async {
    expect(
        await scrypt('password', 'NaCl', 1024, 8, 16),
        'fdbabe1c9d3472007856e7190d01e9fe7c6ad7cbc8237830e77376634b373162'
        '2eaf30d92e22a3886ff109279d9830dac727afb94a83ee6d8360cbdfa2cc0640');
    expect(
        await scrypt('pleaseletmein', 'SodiumChloride', 16384, 8, 1),
        '7023bdcb3afd7348461c06cd81fd38ebfda8fbba904f8e3ea9b543f6545da1f2'
        'd5432955613f0fcf62d49705242a9af9e61e85dc0d651e40dfcf017b45575887');
    final w = Stopwatch()..start();
    await scrypt('correct horse', 'x', 1 << 15, 8, 3);
    // ignore: avoid_print
    print('a backup\'s own: ${w.elapsedMilliseconds} ms');
    await expectLater(scrypt('x', 'x', 1 << 20, 8, 1),
        throwsA(isA<PlatformException>()),
        reason: 'a gigabyte of memory, asked for by a file');
  });

  testWidgets('there and back, and everything that must not open', (_) async {
    final file = File('${dir.path}/b.vartalapbackup');
    final header = Uint8List.fromList(List.generate(75, (i) => i));
    final key = Uint8List.fromList(List.generate(32, (i) => 200 - i));
    final random = Random(1);
    List<int> bytes(int n) => List.generate(n, (_) => random.nextInt(256));
    final chats = File('${dir.path}/chats.db')..writeAsBytesSync(bytes(300000));
    final photo = File('${dir.path}/photo')..writeAsBytesSync(bytes(5000000));
    final empty = File('${dir.path}/empty')..writeAsBytesSync([]);
    Map<String, Object> at({Uint8List? k}) => {
          'uri': Uri.file(file.path).toString(),
          'header': header,
          'key': k ?? key,
        };
    Future<int> write(Map<String, String> files) async =>
        (await channel.invokeMethod<int>('write', {
          ...at(),
          'manifest': '{"hello": 1}',
          'chats': chats.path,
          'files': files,
        }))!;
    final assets = Directory('${dir.path}/assets')..createSync();
    Future<int> read({Uint8List? k}) async =>
        (await channel.invokeMethod<int>('read', {
          ...at(k: k),
          'chats': '${dir.path}/back.db',
          'assets': assets.path,
          'user': 'aaaaaaaaa',
        }))!;
    Matcher code(String code) => throwsA(
        isA<PlatformException>().having((e) => e.code, 'code', code));

    final size = await write({
      'media/obj1': photo.path,
      'media/obj2': empty.path,
      'imported/d-1/IMG 1.jpg': photo.path,
      'media/sub/other': photo.path,
    });
    expect(size, file.lengthSync());
    expect(await read(), 3, reason: 'not the one that names another folder');
    expect(File('${dir.path}/back.db').readAsBytesSync(),
        chats.readAsBytesSync());
    expect(File('${assets.path}/obj1').readAsBytesSync(),
        photo.readAsBytesSync());
    expect(
        File('${assets.path}/imported/aaaaaaaaa/d-1/IMG 1.jpg').lengthSync(),
        5000000);
    expect(
        utf8.decode(
            (await channel.invokeMethod<Uint8List>('manifest', at()))!),
        '{"hello": 1}');

    final whole = file.readAsBytesSync();
    expect(latin1.decode(whole), isNot(contains('manifest.json')));

    // again over it, shorter: nothing of the longer one is left
    expect(await write({}), lessThan(size));
    expect(file.lengthSync(), lessThan(400000));
    expect(await read(), 0);

    await expectLater(read(k: Uint8List(32)), code('damaged'));
    Future<void> broken(List<int> b, String why) async {
      file.writeAsBytesSync(b);
      await expectLater(read(), code('damaged'), reason: why);
    }

    await broken([...whole]..[3000000] ^= 1, 'a bit changed');
    await broken(whole.sublist(0, whole.length - 1), 'cut off');
    const piece = 64 * 1024 + 16;
    await broken(whole.sublist(0, 75 + piece * 20), 'cut off between pieces');
    await broken([
      ...whole.sublist(0, 75 + piece),
      ...whole.sublist(75 + piece * 2, 75 + piece * 3),
      ...whole.sublist(75 + piece, 75 + piece * 2),
      ...whole.sublist(75 + piece * 3),
    ], 'pieces swapped');
    file.deleteSync();
    await expectLater(read(), code('gone'));
  });
}
