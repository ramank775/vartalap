import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

/// Decision 192: this app's build (the Android versionCode), sent to our
/// server as `x-app-build` on every request and on the socket upgrade,
/// and what the server answered. Below its minimum build it refuses us
/// with 426; below its latest it names the latest in `x-latest-app-build`.
class AppBuild {
  AppBuild(this.build);

  final int build;
  bool _upgradeRequired = false;
  int _latest = 0;
  final _changes = StreamController<void>.broadcast();

  /// The server refused this build: only the update screen is left.
  bool get upgradeRequired => _upgradeRequired;

  /// A newer build is out; this one still works.
  bool get updateAvailable => _latest > build;

  Stream<void> get changes => _changes.stream;

  Map<String, String> get headers => {'x-app-build': '$build'};

  /// Every answer from our server goes through here.
  void observe(int status, String? latestHeader) {
    final latest = int.tryParse(latestHeader ?? '') ?? 0;
    final required = _upgradeRequired || status == 426;
    if (required && !_upgradeRequired) {
      print('AppBuild: build $build refused (426), update required');
    }
    if (latest == _latest && required == _upgradeRequired) return;
    _latest = latest;
    _upgradeRequired = required;
    _changes.add(null);
  }
}

/// Adds [AppBuild.headers] to requests for [apiHost] and reports their
/// answers. Anything else (presigned R2 links) passes untouched.
///
/// Every request that fails, to any host, is printed (so it lands in the
/// tester log, decision 281): its method and path (never the query: a
/// signature, a search), then why it failed, or the status and the start
/// of the body, the server's error envelope or the store's XML. One place
/// for every REST client, the uploads included.
class AppBuildClient extends http.BaseClient {
  AppBuildClient(this.appBuild, this.apiHost, [http.Client? inner])
      : _inner = inner ?? http.Client();

  final AppBuild appBuild;
  final String apiHost;
  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final ours = request.url.host == apiHost;
    if (ours) request.headers.addAll(appBuild.headers);
    final what = 'HTTP ${request.method} ${request.url.path}';
    final http.StreamedResponse response;
    try {
      response = await _inner.send(request);
    } catch (e) {
      print('$what failed: $e');
      rethrow;
    }
    if (ours) {
      appBuild.observe(
          response.statusCode, response.headers['x-latest-app-build']);
    }
    if (response.statusCode < 400) return response;
    // An error body is small: read here, then handed on as it came.
    final body = await response.stream.toBytes();
    final why = utf8
        .decode(body, allowMalformed: true)
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    print('$what -> ${response.statusCode}'
        '${why.isEmpty ? '' : ' '}'
        '${why.length > 300 ? '${why.substring(0, 300)}…' : why}');
    return http.StreamedResponse(
      http.ByteStream.fromBytes(body),
      response.statusCode,
      contentLength: body.length,
      request: response.request,
      headers: response.headers,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
  }

  @override
  void close() => _inner.close();
}
