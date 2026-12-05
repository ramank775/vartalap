/// Crop and rotate before a photo goes out, as WhatsApp's editor does
/// (decision 290): in the send preview, and for a profile or group photo
/// (square). The edit is applied when the photo is sized for sending
/// (`preparePhoto`), so the original is never touched.
library vartalap.widgets.photo_editor;

import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:vartalap/services/asset_cache.dart';

/// The whole photo, unturned.
const PhotoEdit kNoEdit = (turns: 0, crop: Rect.fromLTRB(0, 0, 1, 1));

/// Pick a photo from the gallery for a profile or group, crop it square,
/// and size it as an avatar (they render at most a screen wide, and every
/// contact downloads one). The new local path, or null if the user backed
/// out (or there is no picker: a widget test).
Future<String?> pickAvatar(BuildContext context, AssetCache cache) async {
  final XFile? picked;
  try {
    picked = await ImagePicker().pickImage(source: ImageSource.gallery);
  } catch (_) {
    return null;
  }
  if (picked == null || !context.mounted) return null;
  final edit = await Navigator.of(context).push<PhotoEdit>(MaterialPageRoute(
    fullscreenDialog: true,
    builder: (_) => PhotoEditScreen(path: picked!.path, square: true),
  ));
  if (edit == null) return null;
  final ready =
      await preparePhoto(cache, picked.path, edit: edit, maxSide: 640);
  return ready?.path ?? await cache.importPicked(picked.path);
}

/// [path] as [edit] leaves it: turned, then cut to its crop.
class EditedImage extends StatelessWidget {
  final String path;
  final PhotoEdit edit;
  const EditedImage({super.key, required this.path, required this.edit});

  @override
  Widget build(BuildContext context) {
    final c = edit.crop;
    // Align shows a window of its child: this places the crop in it.
    double at(double start, double size) =>
        size >= 1 ? 0 : 2 * start / (1 - size) - 1;
    return FittedBox(
      child: ClipRect(
        child: Align(
          alignment: Alignment(at(c.left, c.width), at(c.top, c.height)),
          widthFactor: c.width,
          heightFactor: c.height,
          child: RotatedBox(
            quarterTurns: edit.turns,
            // Never decode a 12 MP original just to look.
            child: Image.file(File(path), cacheWidth: 1440),
          ),
        ),
      ),
    );
  }
}

/// The editor: the photo with a crop frame to drag by its corners or move
/// whole, and a button that turns it a quarter to the left. [square]
/// keeps the frame square. Pops the [PhotoEdit], null on cancel.
class PhotoEditScreen extends StatefulWidget {
  final String path;
  final PhotoEdit initial;
  final bool square;

  const PhotoEditScreen({
    super.key,
    required this.path,
    this.initial = kNoEdit,
    this.square = false,
  });

  @override
  State<PhotoEditScreen> createState() => _PhotoEditScreenState();
}

class _PhotoEditScreenState extends State<PhotoEditScreen> {
  late final _image = ResizeImage(FileImage(File(widget.path)), width: 1440);
  late int _turns = widget.initial.turns;
  Rect? _crop; // fractions of the turned photo; null until its size is known
  Size? _size; // the photo's, unturned

  /// What a drag is doing: a corner (0 top left, clockwise), or moving.
  int? _corner;

  static const _handle = 32.0;
  static const _min = 48.0;

  @override
  void initState() {
    super.initState();
    _image.resolve(ImageConfiguration.empty).addListener(
      ImageStreamListener((info, _) {
        if (!mounted || _size != null) return;
        setState(() {
          _size =
              Size(info.image.width.toDouble(), info.image.height.toDouble());
          _crop = widget.initial == kNoEdit && widget.square
              ? _centredSquare()
              : widget.initial.crop;
        });
      }),
    );
  }

  Size get _turned => _turns.isOdd ? _size!.flipped : _size!;

  /// The biggest square in the middle, as fractions of the turned photo.
  Rect _centredSquare() {
    final t = _turned;
    final side = math.min(t.width, t.height);
    final w = side / t.width, h = side / t.height;
    return Rect.fromLTWH((1 - w) / 2, (1 - h) / 2, w, h);
  }

  void _rotateLeft() => setState(() {
        // A point (x, y) of the photo is at (y, 1 - x) once it turns left.
        final c = _crop!;
        _crop = Rect.fromLTRB(c.top, 1 - c.right, c.bottom, 1 - c.left);
        _turns = (_turns + 3) % 4;
      });

  void _reset() => setState(() {
        _turns = 0;
        _crop = widget.square ? _centredSquare() : kNoEdit.crop;
      });

  void _done() =>
      Navigator.of(context).pop<PhotoEdit>((turns: _turns, crop: _crop!));

  @override
  Widget build(BuildContext context) {
    final changed = _crop != null &&
        (_turns != 0 ||
            _crop != (widget.square ? _centredSquare() : kNoEdit.crop));
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        leading: IconButton(
          icon: const Icon(Icons.close),
          tooltip: 'Cancel',
          onPressed: () => Navigator.of(context).pop(),
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.rotate_left),
            tooltip: 'Rotate',
            onPressed: _crop == null ? null : _rotateLeft,
          ),
          TextButton(
            onPressed: changed ? _reset : null,
            style: TextButton.styleFrom(
              foregroundColor: Colors.white,
              disabledForegroundColor: Colors.white38,
            ),
            child: const Text('Reset'),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: _crop == null
                  ? const Center(child: CircularProgressIndicator())
                  : LayoutBuilder(builder: (context, box) => _frame(box)),
            ),
            Padding(
              padding: const EdgeInsets.all(16),
              child: Align(
                alignment: Alignment.centerRight,
                child: FilledButton(
                  onPressed: _crop == null ? null : _done,
                  child: const Text('Done'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// The turned photo fitted in [box], the frame over it.
  Widget _frame(BoxConstraints box) {
    final t = _turned;
    final fit = math.min(
        (box.maxWidth - 32) / t.width, (box.maxHeight - 32) / t.height);
    final shown = Size(t.width * fit, t.height * fit);
    Rect px() => Rect.fromLTRB(
          _crop!.left * shown.width,
          _crop!.top * shown.height,
          _crop!.right * shown.width,
          _crop!.bottom * shown.height,
        );
    return Center(
      child: SizedBox.fromSize(
        size: shown,
        child: GestureDetector(
          onPanStart: (d) {
            final r = px();
            final corners = [
              r.topLeft,
              r.topRight,
              r.bottomRight,
              r.bottomLeft
            ];
            final i = corners
                .indexWhere((c) => (c - d.localPosition).distance <= _handle);
            _corner = i >= 0 ? i : (r.contains(d.localPosition) ? -1 : null);
          },
          onPanUpdate: (d) {
            final corner = _corner;
            if (corner == null) return;
            final r = corner < 0
                ? moveCrop(px(), d.delta, shown)
                : dragCrop(px(), corner, d.delta, shown,
                    square: widget.square, min: _min);
            setState(() => _crop = Rect.fromLTRB(
                  r.left / shown.width,
                  r.top / shown.height,
                  r.right / shown.width,
                  r.bottom / shown.height,
                ));
          },
          onPanEnd: (_) => _corner = null,
          child: Stack(
            fit: StackFit.expand,
            children: [
              RotatedBox(
                quarterTurns: _turns,
                child: Image(image: _image, fit: BoxFit.fill),
              ),
              CustomPaint(painter: _CropPainter(px())),
            ],
          ),
        ),
      ),
    );
  }
}

/// [r] (pixels in [box]) with corner [corner] (0 top left, clockwise)
/// moved by [d], kept inside [box] and at least [min] a side; [square]
/// keeps it square, the opposite corner staying put.
Rect dragCrop(Rect r, int corner, Offset d, Size box,
    {bool square = false, double min = 48}) {
  final left = corner == 0 || corner == 3, top = corner == 0 || corner == 1;
  var (l, t, rr, b) = (r.left, r.top, r.right, r.bottom);
  if (left) {
    l = (l + d.dx).clamp(0, rr - min);
  } else {
    rr = (rr + d.dx).clamp(l + min, box.width);
  }
  if (top) {
    t = (t + d.dy).clamp(0, b - min);
  } else {
    b = (b + d.dy).clamp(t + min, box.height);
  }
  if (square) {
    final side = math.min(rr - l, b - t);
    left ? l = rr - side : rr = l + side;
    top ? t = b - side : b = t + side;
  }
  return Rect.fromLTRB(l, t, rr, b);
}

/// [r] moved by [d], kept inside [box].
Rect moveCrop(Rect r, Offset d, Size box) => r.shift(Offset(
      (r.left + d.dx).clamp(0, box.width - r.width) - r.left,
      (r.top + d.dy).clamp(0, box.height - r.height) - r.top,
    ));

/// Dims what the crop leaves out; a white frame with corner marks and a
/// rule-of-thirds grid inside.
class _CropPainter extends CustomPainter {
  final Rect crop;
  _CropPainter(this.crop);

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawPath(
      Path.combine(PathOperation.difference,
          Path()..addRect(Offset.zero & size), Path()..addRect(crop)),
      Paint()..color = Colors.black54,
    );
    final line = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke;
    canvas.drawRect(crop, line..strokeWidth = 1.5);
    final grid = Paint()..color = Colors.white38;
    for (var i = 1; i < 3; i++) {
      final x = crop.left + crop.width * i / 3;
      final y = crop.top + crop.height * i / 3;
      canvas
        ..drawLine(Offset(x, crop.top), Offset(x, crop.bottom), grid)
        ..drawLine(Offset(crop.left, y), Offset(crop.right, y), grid);
    }
    const arm = 18.0;
    final mark = Paint()
      ..color = Colors.white
      ..strokeWidth = 4
      ..style = PaintingStyle.stroke;
    for (final (c, dx, dy) in [
      (crop.topLeft, 1.0, 1.0),
      (crop.topRight, -1.0, 1.0),
      (crop.bottomRight, -1.0, -1.0),
      (crop.bottomLeft, 1.0, -1.0),
    ]) {
      canvas.drawPath(
        Path()
          ..moveTo(c.dx + dx * arm, c.dy)
          ..lineTo(c.dx, c.dy)
          ..lineTo(c.dx, c.dy + dy * arm),
        mark,
      );
    }
  }

  @override
  bool shouldRepaint(_CropPainter old) => old.crop != crop;
}
