/// The WhatsApp export's text, in the shapes Android and iPhone write it.
library vartalap.services.whatsapp_chat_test;

import 'package:flutter_test/flutter_test.dart';
import 'package:vartalap/services/whatsapp_chat.dart';

void main() {
  final now = DateTime(2026, 12, 20);
  WaChat? parse(String s, {bool? dayFirst}) =>
      parseWhatsAppChat(s, dayFirst: dayFirst, now: now);

  test('an Android export: lines, replies over several lines, notices', () {
    final c = parse('''
13/03/24, 9:58 pm - Messages and calls are end-to-end encrypted. Tap to learn more.
13/03/24, 9:58 pm - Asha Iyer: Hi!
13/03/24, 10:05 pm - Ravi: two things:
1. tickets

2. food: dosa
14/03/24, 12:01 am - Asha Iyer: ok
14/03/24, 12:30 pm - Asha Iyer changed their phone number.
not a message, part of the notice
''')!;
    expect(c.messages.map((m) => (m.author, m.text)), [
      ('Asha Iyer', 'Hi!'),
      ('Ravi', 'two things:\n1. tickets\n\n2. food: dosa'),
      ('Asha Iyer', 'ok'),
    ]);
    expect(c.messages.map((m) => m.at), [
      DateTime(2024, 3, 13, 21, 58),
      DateTime(2024, 3, 13, 22, 5),
      DateTime(2024, 3, 14, 0, 1),
    ]);
    expect(c.dayFirst, isTrue);
    expect(c.authors, ['Asha Iyer', 'Ravi']);
  });

  test('an iPhone export: brackets, seconds, hidden marks', () {
    final c = parse('\ufeff[13/03/24, 9:58:01\u202fPM] Asha: '
        '\u200eMessages and calls are end-to-end encrypted.\r\n'
        '[13/03/24, 9:58:07\u202fPM] \u202aAsha\u202c: Hi\r\n'
        '\u200e[13/03/24, 9:59:00\u202fPM] Asha: '
        'look \u200e<attached: 00000003-PHOTO-2024-03-13-21-59-00.jpg>\r\n'
        '[13/03/24, 9:59:30\u202fPM] Ravi: \u200eimage omitted\r\n')!;
    expect(c.messages.map((m) => (m.author, m.text)).first, ('Asha', 'Hi'));
    expect(c.messages[0].at, DateTime(2024, 3, 13, 21, 58, 7));
    expect(c.messages[1].file, '00000003-PHOTO-2024-03-13-21-59-00.jpg');
    expect(c.messages[1].caption, 'look');
    expect(c.messages[2].media, isTrue);
    expect(c.messages[2].file, isNull);
    expect(c.messages[2].text, 'image omitted');
  });

  test('photos and files from Android, in the export and left out', () {
    final c = parse('''
13/03/24, 21:58 - Asha: IMG-20240313-WA0001.jpg (file attached)
at the beach
13/03/24, 21:59 - Asha: House plan, final.pdf (archivo adjunto)
13/03/24, 22:00 - Ravi: <Media omitted>
13/03/24, 22:01 - Ravi: <Multimedia omitido>
13/03/24, 22:02 - Ravi: a < b and b > a
13/03/24, 22:03 - Ravi: null
13/03/24, 22:04 - Ravi: fixed <This message was edited>
''')!;
    expect(c.messages.map((m) => (m.file, m.caption, m.media)), [
      ('IMG-20240313-WA0001.jpg', 'at the beach', true),
      ('House plan, final.pdf', '', true),
      (null, '', true),
      (null, '', true),
      (null, '', false),
      (null, '', false),
    ]);
    expect(c.messages.last.text, 'fixed');
    expect(c.messages.last.edited, isTrue);
  });

  group('day and month', () {
    test('a number over 12 tells them apart', () {
      expect(parse('3/13/24, 9:58 AM - A: x')!.messages.single.at,
          DateTime(2024, 3, 13, 9, 58));
      expect(parse('13/3/24, 9:58 AM - A: x')!.messages.single.at,
          DateTime(2024, 3, 13, 9, 58));
    });

    test('else the order in which time moves forward', () {
      // 1 Feb, 2 Feb, 1 Mar; read the other way it jumps back
      const days = '01/02/24, 10:00 - A: x\n02/02/24, 10:00 - A: y\n'
          '01/03/24, 10:00 - A: z';
      expect(parse(days)!.dayFirst, isTrue);
      const months = '02/01/24, 10:00 - A: x\n02/02/24, 10:00 - A: y\n'
          '03/01/24, 10:00 - A: z';
      expect(parse(months)!.dayFirst, isFalse);
      // 5 July is still to come, 7 May has been
      expect(
          parseWhatsAppChat('05/07/26, 10:00 - A: x',
                  now: DateTime(2026, 6, 15))!
              .dayFirst,
          isFalse);
    });

    test('and when nothing tells, the user is asked', () {
      const both = '03/04/24, 10:00 - A: x';
      expect(parse(both)!.dayFirst, isNull);
      expect(parse(both)!.messages.single.at.month, 4);
      expect(parse(both, dayFirst: false)!.messages.single.at.month, 3);
      expect(parse('04/04/24, 10:00 - A: x')!.dayFirst, isTrue);
    });

    test('other ways to write a date', () {
      for (final d in ['2024-03-13', '2024/03/13', '13.03.24', '13-03-2024']) {
        expect(parse('$d, 09:58 - A: x')!.messages.single.at,
            DateTime(2024, 3, 13, 9, 58),
            reason: d);
      }
      expect(parse('13.03.24 09.58 - A: x')!.messages.single.at,
          DateTime(2024, 3, 13, 9, 58));
    });
  });

  test("the phone's own digits and words for am and pm", () {
    expect(parse('१३/०३/२४, ९:५८ म.उ. - आशा: १२ वाजता')!.messages.single.at,
        DateTime(2024, 3, 13, 21, 58));
    expect(parse('१३/०३/२४, ९:५८ म.उ. - आशा: १२ वाजता')!.messages.single.text,
        '१२ वाजता');
    expect(parse('13/03/24, 9:58 अपराह्न - आशा: x')!.messages.single.at.hour, 21);
    expect(parse('13/03/24, 9:58 p. m. - A: x')!.messages.single.at.hour, 21);
    // unknown words: no import, rather than times 12 hours off
    expect(parse('13/03/24, 9:58 xyzzy - A: x'), isNull);
  });

  test('what is not a chat', () {
    expect(parse(''), isNull);
    expect(parse('Shopping list\n- milk: 2\n- 13/03/24, 10:00'), isNull);
    expect(parse('13/03/24, 9:58 pm - You created this group'), isNull);
  });

  test('text that looks like a message start stays in its message', () {
    final c = parse('13/03/24, 21:58 - Asha: see\n[12/03, 10:05] Ravi: copied\n'
        '99/99/24, 10:00 - X: no such day\n13/03/24, 21:59 - A - B: dash')!;
    expect(c.messages.first.text, startsWith('see\n[12/03, 10:05] Ravi: copied'));
    expect(c.messages.last.author, 'A - B');
    expect(c.messages, hasLength(2));
  });

  test('a long chat is quick', () {
    final b = StringBuffer();
    for (var i = 0; i < 40000; i++) {
      b.writeln('${1 + i ~/ 1500}/03/24, ${i % 24}:05 - ${i.isEven ? 'A' : 'B'}'
          ': message number $i with some words in it');
    }
    final w = Stopwatch()..start();
    expect(parse(b.toString())!.messages, hasLength(40000));
    printOnFailure('${w.elapsedMilliseconds} ms');
    expect(w.elapsedMilliseconds, lessThan(5000));
  });
}
