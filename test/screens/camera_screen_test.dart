/// The in-app camera (decision 292): with no camera it says so, and the
/// gallery button still brings a photo or video back.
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
    final popped = <XFile?>[];
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () async => popped.add(
            await Navigator.of(context).push<XFile>(MaterialPageRoute(
              builder: (_) => CameraScreen(
                  pickFromGallery: () async => XFile('/picked/clip.mp4')),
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
    expect(popped.single?.path, '/picked/clip.mp4');
  });
}
