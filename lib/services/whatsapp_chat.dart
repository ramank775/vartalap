/// Reads the text file in a WhatsApp chat export (decision 342).
///
/// The format is not documented. A message starts a line; lines without a
/// start of their own go on with the one before:
///
///     Android  12/03/24, 10:05 pm - Asha: hello
///     iPhone   [12/03/24, 10:05:33 PM] Asha: hello
///
/// The date, the clock and the words in brackets follow the phone's
/// language, so nothing here depends on English but the times' "pm".
library vartalap.services.whatsapp_chat;

class WaMessage {
  /// Local time as the export has it: to the minute from Android, to the
  /// second from an iPhone.
  final DateTime at;

  /// The name the exporting phone shows for who wrote it.
  final String author;
  final String text;

  /// The photo or file this line may stand for. Someone can also have
  /// typed such a line: it is one only if the export holds the file.
  final String? file;

  /// What was written with [file].
  final String caption;

  /// A photo or file, whether the export brought it along or not.
  final bool media;
  final bool edited;

  const WaMessage({
    required this.at,
    required this.author,
    required this.text,
    this.file,
    this.caption = '',
    this.media = false,
    this.edited = false,
  });
}

class WaChat {
  /// Oldest first, as exported.
  final List<WaMessage> messages;

  /// Whether the day came before the month; null when the dates read
  /// either way, and the user has to say.
  final bool? dayFirst;

  const WaChat(this.messages, this.dayFirst);

  /// Everyone who wrote, who wrote most first.
  List<String> get authors {
    final n = <String, int>{};
    for (final m in messages) {
      n[m.author] = (n[m.author] ?? 0) + 1;
    }
    return n.keys.toList()..sort((a, b) => n[b]!.compareTo(n[a]!));
  }
}

final _head = RegExp(
  r'^[\u200e\u200f]*\[?'
  // the date, in any order
  r'(\d{1,4})([./-]) ?(\d{1,2})\2 ?(\d{1,4})\.?,? +'
  // the time, and "pm" in whatever words
  r'(\d{1,2})[:.](\d{2})(?:[:.](\d{2}))?(?: ?([^\d\]:\u2013-]{1,14}?))??'
  r'(?:\]| [\u2013-]) ',
);
final _author = RegExp(r'^([^\n]+?):(?: |$)');
final _marks = RegExp(r'[\u200e\u200f\u202a-\u202e\u2066-\u2069]');

/// `<attached: 00000012-PHOTO-2024-03-12-10-05-33.jpg>`
final _iphoneFile = RegExp(r'\u200e?<[^<>:\n]+: ([^<>/\n]+\.\w{1,5})>');

/// `IMG-20240312-WA0001.jpg (file attached)`
final _androidFile = RegExp(r'^\u200e?([^/\n]+\.\w{1,5}) \([^()\n]+\)(?:\n|$)');

/// `<Media omitted>`, `image omitted`
final _omitted = RegExp(r'^(?:\u200e?<[^<>\n]+>|\u200e[\w ]+ omitted)(?:\n|$)');
const _editedMark = '<This message was edited>';

/// First digits of the scripts a phone in India, or in Arabic, Persian or
/// Nepali, may write the date in.
const _zeros = [
  0x0660, 0x06f0, 0x0966, 0x09e6, 0x0a66, 0x0ae6, //
  0x0b66, 0x0be6, 0x0c66, 0x0ce6, 0x0d66,
];

/// [line] with plain digits and spaces, as long as it was, so a place in
/// one is the same place in the other.
String _plain(String line) => String.fromCharCodes([
      for (final c in line.codeUnits)
        if (c < 0xa0)
          c
        else if (c == 0xa0 || c == 0x2009 || c == 0x202f)
          0x20
        else
          switch (_zeros.where((z) => c >= z && c < z + 10).firstOrNull) {
            final z? => 0x30 + c - z,
            null => c,
          }
    ]);

/// Hours to add to a 12-hour time for what stands after it; null for
/// words not known here: better no import than twelve hours off.
int? _halfDay(String words) {
  final w = words.replaceAll(RegExp(r'[.\s]'), '').toLowerCase();
  const am = {'am', 'a', 'पूर्वाह्न', 'मपू', 'முற்பகல்', 'ಪೂರ್ವಾಹ್ನ', 'ص', 'قظ'};
  const pm = {'pm', 'p', 'अपराह्न', 'मउ', 'பிற்பகல்', 'ಅಪರಾಹ್ನ', 'م', 'بظ'};
  return am.contains(w)
      ? 0
      : pm.contains(w)
          ? 12
          : null;
}

typedef _Raw = ({int a, int b, int c, int h, int m, int s, StringBuffer? text});

/// Null when [text] is not a WhatsApp chat. [dayFirst] settles the dates
/// when they read either way ([WaChat.dayFirst]); [now] is for tests.
WaChat? parseWhatsAppChat(String text, {bool? dayFirst, DateTime? now}) {
  final raws = <_Raw>[];
  for (var line in text.split('\n')) {
    if (line.endsWith('\r')) line = line.substring(0, line.length - 1);
    if (raws.isEmpty && line.startsWith('\ufeff')) line = line.substring(1);
    // Only the start is looked at: a long line is not copied for it.
    final h = _head.firstMatch(
        _plain(line.length > 64 ? line.substring(0, 64) : line));
    final raw = h == null ? null : _raw(h, line);
    if (raw != null) {
      raws.add(raw);
    } else if (raws.isNotEmpty) {
      raws.last.text?.write('\n$line');
    }
  }
  if (raws.every((r) => r.text == null)) return null;

  final order = _dayFirst(raws, now ?? DateTime.now());
  final days = dayFirst ?? order ?? true;
  final messages = <WaMessage>[];
  for (final r in raws) {
    final body = r.text?.toString();
    if (body == null) continue;
    final at = _date(r, days);
    final colon = _author.firstMatch(body)!;
    final m = at == null
        ? null
        : _message(at, body.substring(0, colon.end).trimRight(),
            body.substring(colon.end));
    if (m != null) messages.add(m);
  }
  return messages.isEmpty ? null : WaChat(messages, order);
}

/// What [h] says, or null when it is no time of day. `text`: everything
/// after the time when someone wrote it, null for WhatsApp's own lines
/// ("Messages and calls are end-to-end encrypted").
_Raw? _raw(RegExpMatch h, String line) {
  int n(int i) => int.parse(h[i]!);
  var hour = n(5);
  if (h[8] case final words?) {
    final add = _halfDay(words);
    if (add == null || hour < 1 || hour > 12) return null;
    hour = hour % 12 + add;
  }
  if (hour > 23 || n(6) > 59) return null;
  final rest = line.substring(h.end);
  return (
    a: n(1),
    b: n(3),
    c: n(4),
    h: hour,
    m: n(6),
    s: h[7] == null ? 0 : n(7),
    text: _author.hasMatch(rest) ? (StringBuffer()..write(rest)) : null,
  );
}

DateTime? _date(_Raw r, bool dayFirst) {
  final (y, mo, d) = r.a > 31
      ? (r.a, r.b, r.c)
      : dayFirst
          ? (r.c, r.b, r.a)
          : (r.c, r.a, r.b);
  if (mo < 1 || mo > 12 || d < 1 || d > 31) return null;
  return DateTime(y < 100 ? 2000 + y : y, mo, d, r.h, r.m, r.s);
}

/// Day before month? A number over 12 tells. If there is none, the right
/// order is the one in which time moves forward, and not past [now].
bool? _dayFirst(List<_Raw> raws, DateTime now) {
  if (raws.first.a > 31) return true; // year first: never the question
  final days = raws.where((r) => r.a > 12).length;
  final months = raws.where((r) => r.b > 12).length;
  if (days != months) return days > months;
  int wrong(bool dayFirst) {
    var n = 0;
    DateTime? last;
    for (final r in raws) {
      final at = _date(r, dayFirst);
      if (at == null) continue;
      if (at.isAfter(now) || last != null && at.isBefore(last)) n++;
      last = at;
    }
    return n;
  }

  final asDays = wrong(true), asMonths = wrong(false);
  // 05/05/24 is the same day either way
  if (asDays == asMonths) return raws.every((r) => r.a == r.b) ? true : null;
  return asDays < asMonths;
}

WaMessage? _message(DateTime at, String head, String body) {
  final author = head
      .substring(0, head.length - 1)
      .replaceAll(_marks, '')
      .trim();
  var text = body.trimRight();
  final edited = text.endsWith(_editedMark);
  if (edited) {
    text = text.substring(0, text.length - _editedMark.length).trimRight();
  }
  final file = _androidFile.firstMatch(text) ?? _iphoneFile.firstMatch(text);
  final media = file != null || _omitted.hasMatch(text);
  final fromWhatsApp = text.startsWith('\u200e');
  final clean = text.replaceAll('\u200e', '').trim();
  // Android writes "null" for what it cannot export. An iPhone puts
  // WhatsApp's own notice under the other person's name.
  if (author.isEmpty ||
      clean.isEmpty ||
      clean == 'null' ||
      fromWhatsApp && clean.contains('end-to-end encrypted')) {
    return null;
  }
  return WaMessage(
    at: at,
    author: author,
    text: clean,
    file: file?[1],
    caption: file == null
        ? ''
        : text.replaceRange(file.start, file.end, '').replaceAll('\u200e', '').trim(),
    media: media,
    edited: edited,
  );
}
