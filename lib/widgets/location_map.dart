/// Maps (decision 135 amended, owner 2026-11-07): OpenStreetMap's own
/// tiles through flutter_map, with no key and no Google SDK.
///
/// OSM's tile usage policy, and how it is kept: the app's id in the
/// User-Agent; "© OpenStreetMap contributors" on every map; tiles only
/// for a map on screen (flutter_map asks for the visible ones, nothing is
/// prefetched or bulk downloaded); the HTTP cache headers honoured
/// (flutter_map's built-in disk cache) over one kept-alive connection.
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:http/http.dart' as http;
import 'package:http/retry.dart';
import 'package:latlong2/latlong.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:vartalap/utils/rich_message.dart';
import 'package:vartalap/widgets/avator.dart';

const kOsmAttribution = '© OpenStreetMap contributors';

/// One client for every map, so tiles share a connection; never closed.
final http.Client _http = RetryClient(http.Client());

/// The tiles every map draws. Tests swap in a blank layer: no network.
Widget Function() mapTiles = () => TileLayer(
      urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
      userAgentPackageName: 'com.one9x.vartalap',
      maxNativeZoom: 19,
      // One per layer: a layer disposes its provider.
      tileProvider: NetworkTileProvider(
        httpClient: _http,
        silenceExceptions: true,
        cachingProvider: BuiltInMapCachingProvider.getOrCreateInstance(
            maxCacheSize: 50000000),
      ),
    );

/// Someone on a live location map: [pin] drawn with its tip on [point].
typedef MapPin = ({GeoPoint point, Widget pin});

/// [point] on a map: a red pin (or [pins], people), each position's
/// accuracy as a circle when known, and OSM's attribution. Pans and zooms
/// only when [interactive]. [showAll] opens it with every pin in view.
class LocationMap extends StatelessWidget {
  final GeoPoint point;
  final List<MapPin>? pins;
  final bool interactive;
  final bool showAll;
  final double zoom;
  final MapController? controller;

  /// The map is drawn: [controller] can move it from now on.
  final VoidCallback? onReady;

  /// The viewer moved the map by hand.
  final VoidCallback? onUserMove;

  const LocationMap({
    super.key,
    required this.point,
    this.pins,
    this.interactive = false,
    this.showAll = false,
    this.zoom = 16,
    this.controller,
    this.onReady,
    this.onUserMove,
  });

  @override
  Widget build(BuildContext context) {
    final pins = this.pins ??
        [
          (
            point: point,
            pin: const Align(
              alignment: Alignment.bottomCenter,
              child:
                  Icon(Icons.location_on, color: Color(0xFFE53935), size: 40),
            ),
          ),
        ];
    const blue = Color(0xFF1E88E5);
    LatLng at(GeoPoint p) => LatLng(p.lat, p.lng);
    return FlutterMap(
      mapController: controller,
      options: MapOptions(
        initialCenter: at(point),
        initialZoom: zoom,
        initialCameraFit: showAll && pins.length > 1
            ? CameraFit.coordinates(
                coordinates: [for (final p in pins) at(p.point)],
                padding: kPinsPadding,
                maxZoom: zoom,
              )
            : null,
        maxZoom: 19,
        onMapReady: onReady,
        onPositionChanged: onUserMove == null
            ? null
            : (_, byHand) {
                if (byHand) onUserMove!();
              },
        interactionOptions: InteractionOptions(
          flags: interactive
              ? InteractiveFlag.all & ~InteractiveFlag.rotate
              : InteractiveFlag.none,
        ),
      ),
      children: [
        mapTiles(),
        CircleLayer(circles: [
          for (final p in pins)
            if (p.point.accuracyM case final m? when m > 0)
              CircleMarker(
                point: at(p.point),
                radius: m,
                useRadiusInMeter: true,
                color: blue.withValues(alpha: 0.15),
                borderColor: blue.withValues(alpha: 0.5),
                borderStrokeWidth: 1,
              ),
        ]),
        MarkerLayer(markers: [
          for (final p in pins)
            Marker(
              point: at(p.point),
              width: PersonPin.size.width,
              height: PersonPin.size.height,
              // The pin's tip on the point.
              alignment: Alignment.topCenter,
              child: p.pin,
            ),
        ]),
        Align(
          alignment: Alignment.bottomRight,
          child: GestureDetector(
            onTap: interactive
                ? () => launchUrl(
                      Uri.parse('https://www.openstreetmap.org/copyright'),
                      mode: LaunchMode.externalApplication,
                    ).catchError((_) => false)
                : null,
            child: const ColoredBox(
              color: Color(0xB3FFFFFF),
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                child: Text(kOsmAttribution,
                    style: TextStyle(fontSize: 10, color: Colors.black87)),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Room around the pins when a map fits them all: a pin stands above
/// its point, and none goes under the live location map's button.
const kPinsPadding = EdgeInsets.fromLTRB(80, 72, 80, 24);

/// The map on a bubble: fixed height so the chat never jumps, and dead to
/// touch so the bubble's tap and long press work over it. A new [point]
/// moves the same map (a new one would show blank tiles for a moment on
/// every live location position). [ended] greys it, like an ended live
/// location. [pin]: the sharer's ([PersonPin]) in place of the red one.
class MapThumbnail extends StatefulWidget {
  final GeoPoint point;
  final bool ended;
  final double height;
  final Widget? pin;

  const MapThumbnail({
    super.key,
    required this.point,
    this.ended = false,
    this.height = 140,
    this.pin,
  });

  @override
  State<MapThumbnail> createState() => _MapThumbnailState();
}

class _MapThumbnailState extends State<MapThumbnail> {
  final _map = MapController();
  bool _ready = false;

  @override
  void didUpdateWidget(MapThumbnail old) {
    super.didUpdateWidget(old);
    final p = widget.point;
    if (_ready && (p.lat != old.point.lat || p.lng != old.point.lng)) {
      _map.move(LatLng(p.lat, p.lng), _map.camera.zoom);
    }
  }

  @override
  void dispose() {
    _map.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final point = widget.point;
    final pin = widget.pin;
    return SizedBox(
      height: widget.height,
      child: IgnorePointer(
        child: RepaintBoundary(
          // Always filtered, so ending a share keeps the same map.
          child: ColorFiltered(
            colorFilter: widget.ended
                ? const ColorFilter.matrix([
                    0.2126, 0.7152, 0.0722, 0, 0, //
                    0.2126, 0.7152, 0.0722, 0, 0, //
                    0.2126, 0.7152, 0.0722, 0, 0, //
                    0, 0, 0, 0.6, 0,
                  ])
                : const ColorFilter.mode(Colors.transparent, BlendMode.dst),
            child: LocationMap(
              point: point,
              pins: pin == null ? null : [(point: point, pin: pin)],
              controller: _map,
              onReady: () => _ready = true,
            ),
          ),
        ),
      ),
    );
  }
}

/// A person on a live location map, WhatsApp's way: their photo (or
/// initials) in a white ring, its point on where they are.
class PersonPin extends StatelessWidget {
  final String userId;
  final String name;
  final String? photo;

  static const size = Size(48, 56);

  const PersonPin({
    super.key,
    required this.userId,
    required this.name,
    this.photo,
  });

  @override
  Widget build(BuildContext context) => SizedBox.fromSize(
        size: size,
        child: Stack(
          alignment: Alignment.topCenter,
          children: [
            // A square on its corner, half under the ring: the point.
            Positioned(
              top: 34,
              child: Transform.rotate(
                angle: math.pi / 4,
                child: const ColoredBox(
                  color: Colors.white,
                  child: SizedBox.square(dimension: 15),
                ),
              ),
            ),
            Container(
              width: 48,
              height: 48,
              padding: const EdgeInsets.all(3),
              decoration: const BoxDecoration(
                color: Colors.white,
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(
                      color: Color(0x40000000),
                      blurRadius: 4,
                      offset: Offset(0, 1)),
                ],
              ),
              child: Avator(
                text: initialsName(context, userId, name),
                width: 42,
                height: 42,
                avatarUrl: photo,
                seed: personSeed(context, userId),
              ),
            ),
          ],
        ),
      );
}
