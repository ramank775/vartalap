/// The in-app camera (decision 292): with no camera it says so, and the
/// gallery button still brings photos and videos back, all of them.
library;

import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vartalap/screens/chat/camera_screen.dart';

class _NoCameras extends CameraPlatform {
  @override
  Future<List<CameraDescription>> availableCameras() async => const [];
}

void main() {
  setUp(() => CameraPlatform.instance = _NoCameras());

  testWidgets('no camera: it says so, and Gallery picks instead',
      (tester) async {
    final popped = <List<XFile>?>[];
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () async => popped.add(
            await Navigator.of(context).push<List<XFile>>(MaterialPageRoute(
              builder: (_) => CameraScreen(
                  pickFromGallery: () async =>
                      [XFile('/picked/clip.mp4'), XFile('/picked/goa.jpg')]),
            )),
          ),
          child: const Text('open'),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('No camera found'), findsOneWidget);
    expect(find.bySemanticsLabel('Take photo'), findsOneWidget);
    expect(find.text('Photo'), findsOneWidget);
    expect(find.text('Video'), findsOneWidget);

    await tester.tap(find.byTooltip('Gallery'));
    await tester.pumpAndSettle();
    expect([for (final f in popped.single!) f.path],
        ['/picked/clip.mp4', '/picked/goa.jpg']);
  });
}
