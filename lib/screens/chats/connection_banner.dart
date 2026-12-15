/// "Can't connect" above the chat list (decision 269): once the socket's
/// upgrade has failed [ConnectionBanner.showAfter] times in a row while
/// the phone has a network, the reason in plain words, with Try again
/// and Report. Before, the title said "Connecting…" for good, so a user
/// on a Wi-Fi that blocks us could neither tell why nor tell us.
library vartalap.screens.chats.connection_banner;

import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:vartalap/services/crash_reports.dart';
import 'package:vartalap/theme/theme.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

/// What [e] ([WsTransport.failure]'s error) means, for the user, and the
/// error itself for the report (never holds the access key).
({String title, String advice, String technical}) describeConnectError(
    Object e) {
  const signIn = 'If this is hotel or public Wi-Fi, open a website in your '
      'browser to sign in to it first. Otherwise try mobile data or '
      'another Wi-Fi.';
  final status = WsTransport.upgradeStatus(e);
  final (title, advice) = switch (e) {
    _ when status == 403 => (
        'Vartalap is blocked on this network',
        'Our server refused connections from this network (HTTP 403). '
            'Some hotel, office and public Wi-Fi cause this. Use mobile '
            'data or another Wi-Fi for now, and send us a report so we '
            'can fix it.'
      ),
    _ when status != null && status >= 500 => (
        "Vartalap's server isn't answering",
        'The problem is on our side (HTTP $status). Send us a report if '
            'it lasts.'
      ),
    _ when status != null => (
        "Vartalap can't connect",
        'Our server refused the connection (HTTP $status). Send us a '
            'report so we can look into it.'
      ),
    TlsException() => (
        'Secure connection blocked',
        "Something on this network is interfering with Vartalap's "
            "encrypted connection. Check that your phone's date and time "
            'are right, then try mobile data or another Wi-Fi.'
      ),
    SocketException(:final message) when message.contains('host lookup') => (
        "Can't find Vartalap's server",
        "This network can't look up our server. $signIn"
      ),
    SocketException() || TimeoutException() => (
        "Can't reach Vartalap's server",
        "This network isn't letting Vartalap through. $signIn"
      ),
    _ => ("Vartalap can't connect", 'Send us a report so we can look into it.'),
  };
  final text = '$e';
  final technical = (text.startsWith('${e.runtimeType}')
          ? text
          : '${e.runtimeType}: $text')
      .replaceAll(RegExp(r'accesskey\.\S+'), 'accesskey.…');
  return (
    title: title,
    advice: advice,
    technical: technical.length > 500 ? technical.substring(0, 500) : technical,
  );
}

class ConnectionBanner extends StatelessWidget {
  final WsTransport? ws;

  /// Its state is the phone's network: none means "Waiting for network…"
  /// in the title says it all.
  final RestTransport? rest;

  /// Failed upgrades in a row before the banner shows: the 1, 2 and 4 s
  /// retries ride out a network switch without a flash of it.
  static const showAfter = 3;

  const ConnectionBanner({super.key, required this.ws, required this.rest});

  @override
  Widget build(BuildContext context) {
    final ws = this.ws;
    if (ws == null) return const SizedBox.shrink();
    return StreamBuilder<TransportState>(
      stream: ws.state,
      builder: (context, _) => StreamBuilder<TransportState>(
        stream: rest?.state,
        builder: (context, _) {
          final failure = ws.failure;
          if (failure == null ||
              failure.count < showAfter ||
              ws.currentState == TransportState.connected ||
              rest?.currentState == TransportState.disconnected ||
              // the update banner and screen say it (decision 192)
              WsTransport.upgradeStatus(failure.error) == 426) {
            return const SizedBox.shrink();
          }
          final problem = describeConnectError(failure.error);
          final scheme = Theme.of(context).colorScheme;
          return Material(
            color: scheme.errorContainer,
            child: InkWell(
              onTap: () => _details(context, ws),
              child: Padding(
                padding: const EdgeInsets.only(left: kSpaceMd),
                child: Row(
                  children: [
                    Icon(Icons.cloud_off,
                        size: 20, color: scheme.onErrorContainer),
                    const SizedBox(width: kSpaceSm),
                    Expanded(
                      child: Text(problem.title,
                          style: TextStyle(color: scheme.onErrorContainer)),
                    ),
                    TextButton(
                      onPressed: () => _details(context, ws),
                      child: const Text('Details'),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _details(BuildContext context, WsTransport ws) {
    final failure = ws.failure;
    if (failure == null) return Future.value();
    final problem = describeConnectError(failure.error);
    final reports = CrashReports.instance;
    return showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(problem.title),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${problem.advice}\n\nVartalap keeps trying meanwhile.'),
            const SizedBox(height: kSpaceMd),
            SelectableText(
              problem.technical,
              style: Theme.of(ctx).textTheme.bodySmall,
            ),
          ],
        ),
        actions: [
          if (reports != null)
            TextButton(
              onPressed: () {
                Navigator.of(ctx).pop();
                unawaited(_report(
                  context,
                  ws,
                  reports,
                  '${failure.count} failed attempts since '
                  '${failure.since.toUtc().toIso8601String()}\n'
                  'Server: ${ws.endpoint.host}\n'
                  '${problem.title}\n'
                  '${problem.technical}\n',
                ));
              },
              child: const Text('Report'),
            ),
          TextButton(
            onPressed: () {
              Navigator.of(ctx).pop();
              unawaited(ws.start());
            },
            child: const Text('Try again'),
          ),
        ],
      ),
    );
  }

  /// What we need to know is asked here, never left in the mail for the
  /// user to fill in (decision 324); the network is read, not asked.
  /// Nothing is required: skipped or tapped away, it goes all the same.
  Future<void> _report(BuildContext context, WsTransport ws,
      CrashReports reports, String failure) async {
    // read while the user answers; a slow platform never holds it up
    final reading = Connectivity()
        .checkConnectivity()
        .timeout(const Duration(seconds: 2))
        .catchError((Object _) => <ConnectivityResult>[]);
    final where = await showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('Where are you?'),
        children: [
          for (final place in const [
            'Home',
            'Office',
            'Hotel',
            'Café or other public place',
            'Somewhere else',
          ])
            SimpleDialogOption(
              onPressed: () => Navigator.of(ctx).pop(place),
              child: Text(place),
            ),
          SimpleDialogOption(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Skip'),
          ),
        ],
      ),
    );
    final network = (await reading).map((r) => r.name).join(', ');
    await reports.mailUs(
      "Vartalap can't connect (build ${reports.build.split('+').last})",
      'Where: ${where ?? 'not answered'}\n'
      'Network: ${network.isEmpty ? 'unknown' : network}\n'
      '${DateTime.now().toUtc().toIso8601String()}: $failure'
      'Now: ${ws.currentState.name}\n',
    );
  }
}
