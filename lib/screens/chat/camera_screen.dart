/// The in-app camera (decision 292), laid out like the phone's own: the
/// live view, Photo and Video, the shutter, flip and flash, and the
/// gallery a tap away at the bottom left. What it takes or picks goes on
/// to the send preview, where it can be edited.
library vartalap.screens.chat.camera_screen;

import 'dart:async';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:vartalap/services/tester_log.dart';
import 'package:vartalap/screens/chat/voice_note.dart' show mmss;

Future<XFile?> _gallery() => ImagePicker().pickMedia();

/// Pops the photo or video taken, or the one picked from the gallery;
/// null on close.
class CameraScreen extends StatefulWidget {
  /// The gallery (the system photo picker); tests replace it.
  final Future<XFile?> Function() pickFromGallery;

  const CameraScreen({super.key, this.pickFromGallery = _gallery});

  @override
  State<CameraScreen> createState() => _CameraScreenState();
}

class _CameraScreenState extends State<CameraScreen>
    with WidgetsBindingObserver {
  List<CameraDescription> _cameras = const [];
  int _lens = 0;
  CameraController? _camera;
  String? _error;

  bool _video = false;
  FlashMode _flash = FlashMode.off;
  final _recording = Stopwatch();
  Timer? _tick;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _open();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _tick?.cancel();
    _camera?.dispose();
    super.dispose();
  }

  // The camera is let go while the app is away (the gallery, another
  // app) and taken again on return, as the plugin asks.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive) {
      final camera = _camera;
      if (camera == null || _recording.isRunning) return;
      setState(() => _camera = null);
      camera.dispose();
    } else if (state == AppLifecycleState.resumed && _camera == null) {
      _open();
    }
  }

  Future<void> _open() async {
    try {
      if (_cameras.isEmpty) _cameras = await availableCameras();
      if (_cameras.isEmpty) {
        if (mounted) setState(() => _error = 'No camera found');
        return;
      }
      // Asks for the camera and the microphone itself; without the
      // microphone a video records with no sound.
      final camera = CameraController(_cameras[_lens], ResolutionPreset.high);
      await camera.initialize();
      await camera.setFlashMode(_flash).catchError((_) {});
      if (!mounted) return await camera.dispose();
      setState(() {
        _camera = camera;
        _error = null;
      });
    } on CameraException catch (e) {
      logFailure('Camera open', e);
      if (mounted) {
        setState(() => _error =
            "Couldn't open the camera. Allow Vartalap to use it in Settings.");
      }
    }
  }

  Future<void> _flip() async {
    final old = _camera;
    setState(() {
      _lens = (_lens + 1) % _cameras.length;
      _camera = null;
    });
    await old?.dispose();
    await _open();
  }

  /// Photo: off, auto, on. Video: off or the torch.
  Future<void> _nextFlash() async {
    final next = _video
        ? (_flash == FlashMode.torch ? FlashMode.off : FlashMode.torch)
        : switch (_flash) {
            FlashMode.off => FlashMode.auto,
            FlashMode.auto => FlashMode.always,
            _ => FlashMode.off,
          };
    setState(() => _flash = next);
    await _camera?.setFlashMode(next).catchError((_) {});
  }

  Future<void> _mode(bool video) async {
    if (video == _video || _recording.isRunning) return;
    setState(() {
      _video = video;
      _flash = FlashMode.off;
    });
    await _camera?.setFlashMode(FlashMode.off).catchError((_) {});
  }

  Future<void> _shutter() async {
    final camera = _camera;
    if (camera == null || _busy) return;
    setState(() => _busy = true);
    try {
      if (!_video) {
        final photo = await camera.takePicture();
        if (mounted) Navigator.of(context).pop(photo);
      } else if (!_recording.isRunning) {
        await camera.startVideoRecording();
        _recording
          ..reset()
          ..start();
        _tick =
            Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
      } else {
        _tick?.cancel();
        _recording.stop();
        final video = await camera.stopVideoRecording();
        if (mounted) Navigator.of(context).pop(video);
      }
    } on CameraException catch (e) {
      logFailure('Camera capture', e);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text("Couldn't use the camera")));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _fromGallery() async {
    final picked = await widget.pickFromGallery();
    if (picked != null && mounted) Navigator.of(context).pop(picked);
  }

  @override
  Widget build(BuildContext context) {
    final camera = _camera;
    final recording = _recording.isRunning;
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(
          children: [
            SizedBox(
              height: 56,
              child: Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.close, color: Colors.white),
                    tooltip: 'Close',
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                  Expanded(
                    child: recording
                        ? Text(
                            mmss(_recording.elapsed),
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                                color: Colors.redAccent, fontSize: 18),
                          )
                        : const SizedBox(),
                  ),
                  IconButton(
                    icon: Icon(
                      switch (_flash) {
                        FlashMode.auto => Icons.flash_auto,
                        FlashMode.always || FlashMode.torch => Icons.flash_on,
                        _ => Icons.flash_off,
                      },
                      color: Colors.white,
                    ),
                    tooltip: 'Flash',
                    onPressed: camera == null ? null : _nextFlash,
                  ),
                ],
              ),
            ),
            Expanded(
              child: Center(
                child: _error != null
                    ? _Problem(_error!)
                    : camera == null
                        ? const CircularProgressIndicator(color: Colors.white)
                        : CameraPreview(camera),
              ),
            ),
            if (!recording)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    _ModeLabel('Photo', !_video, () => _mode(false)),
                    const SizedBox(width: 24),
                    _ModeLabel('Video', _video, () => _mode(true)),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  _RoundButton(
                    icon: Icons.photo_library_outlined,
                    tooltip: 'Gallery',
                    onPressed: recording ? null : _fromGallery,
                  ),
                  _Shutter(
                    video: _video,
                    recording: recording,
                    onPressed: camera == null ? null : _shutter,
                  ),
                  _RoundButton(
                    icon: Icons.flip_camera_android_outlined,
                    tooltip: 'Flip camera',
                    onPressed:
                        camera == null || recording || _cameras.length < 2
                            ? null
                            : _flip,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Problem extends StatelessWidget {
  final String text;
  const _Problem(this.text);

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.no_photography_outlined,
                color: Colors.white70, size: 48),
            const SizedBox(height: 16),
            Text(text,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white)),
            const SizedBox(height: 16),
            TextButton(
              onPressed: openAppSettings,
              child: const Text('Open settings'),
            ),
          ],
        ),
      );
}

class _ModeLabel extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;
  const _ModeLabel(this.label, this.selected, this.onTap);

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        selected: selected,
        child: GestureDetector(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Text(
              label,
              style: TextStyle(
                color: selected ? Colors.amber : Colors.white70,
                fontSize: 15,
                fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
              ),
            ),
          ),
        ),
      );
}

class _RoundButton extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  const _RoundButton(
      {required this.icon, required this.tooltip, this.onPressed});

  @override
  Widget build(BuildContext context) => IconButton(
        iconSize: 28,
        tooltip: tooltip,
        style: IconButton.styleFrom(
          backgroundColor: Colors.white12,
          foregroundColor: Colors.white,
          disabledForegroundColor: Colors.white24,
          fixedSize: const Size(52, 52),
        ),
        onPressed: onPressed,
        icon: Icon(icon),
      );
}

/// A white ring: white inside for a photo, red for a video, a red
/// square while recording.
class _Shutter extends StatelessWidget {
  final bool video;
  final bool recording;
  final VoidCallback? onPressed;
  const _Shutter(
      {required this.video, required this.recording, this.onPressed});

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        label: recording
            ? 'Stop recording'
            : video
                ? 'Record video'
                : 'Take photo',
        child: GestureDetector(
          onTap: onPressed,
          child: Container(
            width: 76,
            height: 76,
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: Colors.white, width: 4),
            ),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 150),
              margin: EdgeInsets.all(recording ? 14 : 0),
              decoration: BoxDecoration(
                color: video ? Colors.red : Colors.white,
                borderRadius: BorderRadius.circular(recording ? 6 : 38),
              ),
            ),
          ),
        ),
      );
}
