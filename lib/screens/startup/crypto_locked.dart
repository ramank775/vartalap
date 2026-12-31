/// Shown when this phone cannot open the signed-in account's encryption
/// keys (a lost or unreadable wrapping key): the chats stay closed until
/// the user tries again or starts this phone's encryption over. With a
/// [CryptoLockedScreen.failure] its database did not open: the screen says
/// why, and offers to try again or report it.
library vartalap.screens.startup.crypto_locked;

import 'package:flutter/material.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show DatabaseException;
import 'package:vartalap/services/crash_reports.dart';
import 'package:vartalap/theme/theme.dart';
import 'package:vartalap/widgets/app_logo.dart';

/// An account whose database would not open.
typedef OpenFailure = ({String userId, Object error, StackTrace stack});

class CryptoLockedScreen extends StatefulWidget {
  final Future<void> Function() onRetry;

  /// Unset with a [failure]: nothing is wrong with the keys.
  final Future<void> Function()? onReset;
  final OpenFailure? failure;

  const CryptoLockedScreen({
    super.key,
    required this.onRetry,
    this.onReset,
    this.failure,
  }) : assert((onReset == null) != (failure == null));

  @override
  State<CryptoLockedScreen> createState() => _CryptoLockedScreenState();
}

class _CryptoLockedScreenState extends State<CryptoLockedScreen> {
  bool _working = false;

  Future<void> _run(Future<void> Function() action) async {
    setState(() => _working = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _confirmReset() async {
    final reset = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Reset encryption?'),
        content: const Text(
            'Messages that arrived for the old keys can no longer be read. '
            'Your chats on this phone stay.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Reset'),
          ),
        ],
      ),
    );
    if (reset == true) await _run(widget.onReset!);
  }

  /// SQLite's primary result code, when it is SQLite that failed.
  int? get _sqlite => switch (widget.failure?.error) {
        final DatabaseException e => (e.getResultCode() ?? 0) & 0xff,
        _ => null,
      };

  (String, String) get _said {
    if (widget.failure == null) {
      return (
        "Can't unlock your messages",
        'Vartalap could not read the keys that protect your messages on this '
            'phone. Try again, or reset encryption: your chats stay, and your '
            'contacts will see that your security code changed.',
      );
    }
    return switch (_sqlite) {
      5 || 6 => (
          'Your chats are still busy',
          'Vartalap is still working on your chats in the background, so they '
              "can't open yet. They are safe on this phone. Wait a few seconds "
              'and try again.\n\nIf it keeps happening, please report it so we '
              'can fix it.',
        ),
      13 => (
          'Your phone is full',
          'Vartalap needs some free space to open your chats. They are still '
              "on this phone. Delete files or apps you don't need, then try "
              'again.\n\nIf there is enough space, please report it so we can '
              'fix it.',
        ),
      _ => (
          "Can't open your chats",
          'Something went wrong with the chats saved on this phone. Try '
              "again, but don't uninstall Vartalap: that deletes them.\n\n"
              'If they still do not open, please report it so we can help.',
        ),
    };
  }

  /// The error's type, code and frames, never its message: that can quote
  /// a chat.
  Future<void> _report() async {
    final messenger = ScaffoldMessenger.of(context);
    final (:error, :stack, userId: _) = widget.failure!;
    final reports = CrashReports.instance;
    final sent = await reports?.mailUs(
          "Vartalap can't open chats (build ${reports.build.split('+').last})",
          '${error.runtimeType}, SQLite code ${_sqlite ?? 'none'}\n$stack',
        ) ??
        false;
    if (!sent) {
      messenger.showSnackBar(const SnackBar(
          content: Text('No email app. Please write to $kCrashReportsTo')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final (title, text) = _said;
    final reset = widget.failure == null;

    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(kSpaceLg),
          child: Column(
            children: [
              // Scrolls: a large font on a small phone does not fit.
              Expanded(
                child: Center(
                  child: SingleChildScrollView(
                    child: Column(
                      children: [
                        const AppLogo(size: 40),
                        const SizedBox(height: kSpaceLg),
                        Text(
                          title,
                          style: textTheme.headlineSmall,
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: kSpaceMd),
                        Text(
                          text,
                          textAlign: TextAlign.center,
                          style: textTheme.bodyMedium?.copyWith(
                            color: scheme.onSurfaceVariant,
                            height: 1.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: kSpaceMd),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  onPressed: _working ? null : () => _run(widget.onRetry),
                  child: const Text('Try again'),
                ),
              ),
              const SizedBox(height: kSpaceSm),
              SizedBox(
                width: double.infinity,
                child: TextButton(
                  onPressed: _working
                      ? null
                      : reset
                          ? _confirmReset
                          : _report,
                  child: Text(reset ? 'Reset encryption' : 'Report'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
