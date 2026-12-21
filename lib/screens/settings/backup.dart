/// Chat backup (decision 344): its settings page, restoring one (from there,
/// or right after signing in on a new phone), and the word above the chat
/// list when backups have stopped working.
library vartalap.screens.settings.backup;

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:vartalap/services/chat_backup.dart';
import 'package:vartalap/theme/theme.dart';
import 'package:vartalap/utils/attachment_text.dart' show humanFileSize;

String _count(int n, String what) =>
    '${NumberFormat.decimalPattern().format(n)} $what${n == 1 ? '' : 's'}';

String _when(int ms) => DateFormat.yMMMd()
    .add_jm()
    .format(DateTime.fromMillisecondsSinceEpoch(ms));

/// [BackupConfig.days] as the user reads it; the ones they can choose.
String backupSchedule(int days) => switch (days) {
      0 => 'Only when I tap Back up now',
      1 => 'Every day',
      7 => 'Every week',
      30 => 'Every month',
      _ => 'Every $days days',
    };
const kBackupSchedules = [1, 7, 30, 0];

/// What stopped the last backup, for the user.
String backupError(String code) => switch (code) {
      'gone' || 'no_password' => "Vartalap can't get to the backup file any "
          'more. Choose where to keep it again.',
      'damaged' => "The backup didn't read back right. Try again, or keep it "
          'somewhere else.',
      _ => "Couldn't write the backup. Check that there is space where you "
          'keep it, and your connection.',
    };

class BackupPage extends StatefulWidget {
  final ChatBackup backup;
  const BackupPage({super.key, required this.backup});

  @override
  State<BackupPage> createState() => _BackupPageState();
}

class _BackupPageState extends State<BackupPage> {
  ChatBackup get _backup => widget.backup;
  late final Future<int> _mediaBytes =
      _backup.mediaFiles().then((found) => found.$2);

  void _say(String text) => ScaffoldMessenger.of(context)
    ..clearSnackBars()
    ..showSnackBar(SnackBar(content: Text(text)));

  Future<void> _run() async {
    try {
      await _backup.run();
      if (mounted) _say('Your chats are backed up');
    } on Exception {
      // the page shows why
    }
  }

  Future<BackupPlace?> _pick() async {
    final place = await _backup.pickNew();
    if (place == null || place.kept) return place;
    if (mounted) {
      _say('Vartalap cannot come back to that place to update the backup. '
          'Choose another.');
    }
    return null;
  }

  Future<void> _turnOn() async {
    final password = await askBackupPassword(context, isNew: true);
    if (password == null) return;
    final media = await _askMedia();
    if (media == null) return;
    final place = await _pick();
    if (place == null) return;
    await _backup.turnOn(password, place, media: media);
    await _run();
  }

  /// Asked once, at turning on, so nobody finds out with a lost phone that
  /// the switch was off. Null: backed out.
  Future<bool?> _askMedia() async {
    final bytes = await _mediaBytes;
    if (!mounted) return null;
    return showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text('Back up photos, videos and files too?'),
        content: Text([
          if (bytes > 0) '${humanFileSize(bytes)} of them are on this phone.',
          'With them, the backup is made every week, on Wi-Fi. Without '
              'them, every day.',
          'You can change this later.',
        ].join('\n\n')),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Messages only'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Include them'),
          ),
        ],
      ),
    );
  }

  Future<void> _changePlace() async {
    final place = await _pick();
    if (place == null) return;
    await _backup.setPlace(place);
    await _run();
  }

  Future<void> _changePassword() async {
    final password = await askBackupPassword(context, isNew: true);
    if (password == null) return;
    await _backup.setPassword(password);
    await _run();
  }

  Future<void> _chooseSchedule(int days) => showDialog<void>(
        context: context,
        builder: (ctx) => SimpleDialog(
          title: const Text('Back up'),
          children: [
            RadioGroup<int>(
              groupValue: days,
              onChanged: (chosen) {
                Navigator.of(ctx).pop();
                if (chosen != null) _backup.setDays(chosen);
              },
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final d in kBackupSchedules)
                    RadioListTile<int>(
                        title: Text(backupSchedule(d)), value: d),
                ],
              ),
            ),
          ],
        ),
      );

  Future<void> _turnOff() async {
    final off = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Turn off backup?'),
        content: const Text('New messages will not be backed up. The backup '
            'you have stays where it is and still opens with its password.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Turn off'),
          ),
        ],
      ),
    );
    if (off == true) await _backup.turnOff();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Chat backup')),
        body: SafeArea(
          top: false,
          child: ListenableBuilder(
            listenable: Listenable.merge([_backup.config, _backup.progress]),
            builder: (context, _) {
              final config = _backup.config.value;
              final progress = _backup.progress.value;
              return ListView(children: [
                if (config == null)
                  ..._off(context)
                else
                  ..._on(context, config, progress),
                ListTile(
                  leading: const Icon(Icons.settings_backup_restore),
                  title: const Text('Restore from a backup'),
                  subtitle: const Text('Adds its chats to the ones here'),
                  enabled: progress == null,
                  onTap: () => restoreBackup(context, _backup),
                ),
              ]);
            },
          ),
        ),
      );

  List<Widget> _off(BuildContext context) => [
        const Padding(
          padding: EdgeInsets.all(kSpaceMd),
          child: Text(
            'Your chats are only on this phone. Back them up to a file, in '
            'your cloud or on the phone, so they are not lost with it.\n\n'
            'The backup is locked with a password only you know. It is kept '
            'up to date by itself when you use Vartalap.',
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(
              horizontal: kSpaceMd, vertical: kSpaceSm),
          child: FilledButton(
            onPressed: _turnOn,
            child: const Text('Turn on backup'),
          ),
        ),
      ];

  List<Widget> _on(
      BuildContext context, BackupConfig config, double? progress) {
    final scheme = Theme.of(context).colorScheme;
    final last = config.lastMs;
    final failed = config.failed;
    return [
      ListTile(
        leading: Icon(
          failed == null ? Icons.cloud_done_outlined : Icons.error_outline,
          color: failed == null ? null : scheme.error,
        ),
        title: Text(last == null
            ? 'No backup yet'
            : 'Last backup: ${_when(last)}'),
        subtitle: Text(progress != null
            ? 'Backing up… ${(progress * 100).floor()}%'
            : failed != null
                ? backupError(failed)
                : [
                    if (config.lastBytes case final bytes?)
                      humanFileSize(bytes),
                    config.days == 0
                        ? 'Only when you tap Back up now'
                        : [
                            backupSchedule(config.days),
                            if (!config.mobileData) 'on Wi-Fi',
                          ].join(', '),
                  ].join(' · ')),
      ),
      if (progress != null)
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: kSpaceMd),
          child: LinearProgressIndicator(value: progress == 0 ? null : progress),
        ),
      Padding(
        padding: const EdgeInsets.symmetric(
            horizontal: kSpaceMd, vertical: kSpaceSm),
        child: FilledButton(
          onPressed: progress == null ? _run : null,
          child: const Text('Back up now'),
        ),
      ),
      ListTile(
        leading: const Icon(Icons.schedule_outlined),
        title: const Text('Back up'),
        subtitle: Text(backupSchedule(config.days)),
        enabled: progress == null,
        onTap: () => _chooseSchedule(config.days),
      ),
      SwitchListTile(
        secondary: const Icon(Icons.signal_cellular_alt),
        title: const Text('Use mobile data'),
        subtitle: Text(config.mobileData
            ? 'When there is no Wi-Fi'
            : 'Waits for Wi-Fi'),
        value: config.mobileData,
        onChanged: progress == null ? _backup.setMobileData : null,
      ),
      FutureBuilder<int>(
        future: _mediaBytes,
        builder: (context, snap) => SwitchListTile(
          secondary: const Icon(Icons.perm_media_outlined),
          title: const Text('Photos, videos and files'),
          subtitle: Text(snap.data == null
              ? 'Back them up too'
              : 'Back them up too: ${humanFileSize(snap.data!)} on this phone'),
          value: config.media,
          onChanged: progress == null ? _backup.setMedia : null,
        ),
      ),
      ListTile(
        leading: const Icon(Icons.folder_outlined),
        title: const Text('Where it is kept'),
        subtitle: Text([
          [config.place, config.name]
              .whereType<String>()
              .where((s) => s.isNotEmpty)
              .join(' · '),
          if (config.onPhone)
            'This is on the phone itself. If the phone is lost, the backup is '
                'too: choose a place in your cloud, or copy it elsewhere.',
        ].join('\n')),
        enabled: progress == null,
        onTap: _changePlace,
      ),
      ListTile(
        leading: const Icon(Icons.password_outlined),
        title: const Text('Change password'),
        enabled: progress == null,
        onTap: _changePassword,
      ),
      ListTile(
        leading: const Icon(Icons.cloud_off_outlined),
        title: const Text('Turn off backup'),
        enabled: progress == null,
        onTap: _turnOff,
      ),
    ];
  }
}

/// A backup's password: a new one, typed twice, or the one that opens a
/// backup. Null on Cancel. [wrong]: the last try was not it.
Future<String?> askBackupPassword(BuildContext context,
        {required bool isNew, bool wrong = false}) =>
    showDialog<String>(
      context: context,
      builder: (_) => _PasswordDialog(isNew: isNew, wrong: wrong),
    );

class _PasswordDialog extends StatefulWidget {
  final bool isNew;
  final bool wrong;
  const _PasswordDialog({required this.isNew, required this.wrong});

  @override
  State<_PasswordDialog> createState() => _PasswordDialogState();
}

class _PasswordDialogState extends State<_PasswordDialog> {
  final _password = TextEditingController();
  final _again = TextEditingController();
  final _againFocus = FocusNode();
  bool _shown = false;
  late String? _error = widget.wrong ? "That isn't its password" : null;

  @override
  void dispose() {
    _password.dispose();
    _again.dispose();
    _againFocus.dispose();
    super.dispose();
  }

  void _done() {
    final password = _password.text;
    final error = password.length < kBackupPasswordMin && widget.isNew
        ? 'At least $kBackupPasswordMin characters'
        : widget.isNew && password != _again.text
            ? 'The two are not the same'
            : null;
    if (error != null || password.isEmpty) {
      setState(() => _error = error);
      return;
    }
    Navigator.of(context).pop(password);
  }

  Widget _field(TextEditingController controller, String label,
          {String? error, bool first = false}) =>
      TextField(
        controller: controller,
        focusNode: first ? null : _againFocus,
        autofocus: first,
        textInputAction:
            first && widget.isNew ? TextInputAction.next : TextInputAction.done,
        obscureText: !_shown,
        enableSuggestions: false,
        autocorrect: false,
        onChanged: (_) {
          if (_error != null) setState(() => _error = null);
        },
        // "next" moves to whatever is next: the eye in this field
        onEditingComplete:
            first && widget.isNew ? _againFocus.requestFocus : _done,
        decoration: InputDecoration(
          labelText: label,
          errorText: error,
          suffixIcon: !first
              ? null
              : IconButton(
                  icon: Icon(_shown
                      ? Icons.visibility_off_outlined
                      : Icons.visibility_outlined),
                  tooltip: _shown ? 'Hide' : 'Show',
                  onPressed: () => setState(() => _shown = !_shown),
                ),
        ),
      );

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(widget.isNew
            ? 'Choose a password for your backup'
            : 'Password of this backup'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (widget.isNew)
                const Padding(
                  padding: EdgeInsets.only(bottom: kSpaceMd),
                  child: Text('Write it down somewhere safe. Nobody can open '
                      'your backup without it, not even us.'),
                ),
              _field(_password, 'Password',
                  first: true, error: widget.isNew ? null : _error),
              if (widget.isNew) ...[
                const SizedBox(height: kSpaceMd),
                _field(_again, 'Password again', error: _error),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          TextButton(onPressed: _done, child: const Text('Continue')),
        ],
      );
}

/// Picks a backup, opens it and adds its chats to the ones here. True once
/// they are.
Future<bool> restoreBackup(BuildContext context, ChatBackup backup) async {
  void say(String text) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  final place = await backup.pickExisting();
  if (place == null) return false;
  OpenedBackup? opened;
  var wrong = false;
  while (opened == null) {
    if (!context.mounted) return false;
    final password =
        await askBackupPassword(context, isNew: false, wrong: wrong);
    if (password == null || !context.mounted) return false;
    try {
      opened = await _whileWaiting(context, backup.open(place, password));
    } on WrongPassword {
      wrong = true;
    } on BackupException catch (e) {
      say(e.message);
      return false;
    }
  }
  if (!context.mounted) return false;
  final go = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Restore this backup?'),
      content: Text([
        'Made ${_when(opened!.made.millisecondsSinceEpoch)}',
        _count(opened.messages, 'message'),
        if (opened.files > 0)
          opened.files == 1
              ? '1 photo or file'
              : '${_count(opened.files, 'photo')} and files',
      ].join('\n')),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Restore'),
        ),
      ],
    ),
  );
  if (go != true || !context.mounted) return false;
  try {
    final added = await _whileWaiting(context, backup.restore(opened),
        progress: backup.progress);
    say(added == 0
        ? 'Nothing new: its messages are all here'
        : 'Restored ${_count(added, 'message')}');
    return true;
  } on BackupException catch (e) {
    say(e.message);
  } catch (_) {
    say("Couldn't restore the backup. Try again.");
  }
  return false;
}

/// [work] behind a dialog that cannot be tapped away.
Future<T> _whileWaiting<T>(BuildContext context, Future<T> work,
    {ValueNotifier<double?>? progress}) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => PopScope(
      canPop: false,
      child: AlertDialog(
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(progress == null
                ? 'Opening the backup…'
                : 'Restoring your chats. Keep Vartalap open.'),
            const SizedBox(height: kSpaceMd),
            if (progress == null)
              const LinearProgressIndicator()
            else
              ValueListenableBuilder<double?>(
                valueListenable: progress,
                builder: (_, done, __) => LinearProgressIndicator(
                    value: done == null || done == 0 ? null : done),
              ),
          ],
        ),
      ),
    ),
  );
  try {
    return await work;
  } finally {
    navigator.pop();
  }
}

/// Right after signing in on a phone that has none of the account's chats.
class RestoreOfferScreen extends StatelessWidget {
  final ChatBackup backup;
  final VoidCallback onDone;

  const RestoreOfferScreen({
    super.key,
    required this.backup,
    required this.onDone,
  });

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(kSpaceLg),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Spacer(),
              Icon(Icons.settings_backup_restore,
                  size: 64, color: scheme.primary),
              const SizedBox(height: kSpaceLg),
              Text('Bring your chats back?',
                  style: text.headlineSmall, textAlign: TextAlign.center),
              const SizedBox(height: kSpaceSm),
              Text(
                'If you backed up your chats before, choose the backup file '
                'and they will be here again. It may be in your cloud, such '
                'as Google Drive, or on this phone.',
                style: text.bodyMedium
                    ?.copyWith(color: scheme.onSurfaceVariant),
                textAlign: TextAlign.center,
              ),
              const Spacer(),
              FilledButton(
                onPressed: () async {
                  if (await restoreBackup(context, backup)) onDone();
                },
                child: const Text('Choose backup file'),
              ),
              TextButton(
                onPressed: onDone,
                child: const Text('Start without it'),
              ),
              Text(
                'You can also do this later, in Settings, Chats.',
                style:
                    text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// "Your chats are not being backed up", above the chat list: a backup that
/// quietly stopped is found out about when the phone is lost.
class BackupBanner extends StatelessWidget {
  final ChatBackup? backup;
  const BackupBanner({super.key, required this.backup});

  @override
  Widget build(BuildContext context) {
    final backup = this.backup;
    if (backup == null) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    return ValueListenableBuilder<BackupConfig?>(
      valueListenable: backup.config,
      builder: (context, config, _) {
        if (config == null ||
            !config.overdue(DateTime.now().millisecondsSinceEpoch)) {
          return const SizedBox.shrink();
        }
        return Material(
          color: scheme.secondaryContainer,
          child: Padding(
            padding: const EdgeInsets.only(left: kSpaceMd),
            child: Row(
              children: [
                Icon(Icons.cloud_off_outlined,
                    size: 20, color: scheme.onSecondaryContainer),
                const SizedBox(width: kSpaceSm),
                Expanded(
                  child: Text(
                    'Your chats are not being backed up',
                    style: TextStyle(color: scheme.onSecondaryContainer),
                  ),
                ),
                TextButton(
                  onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                          builder: (_) => BackupPage(backup: backup))),
                  child: const Text('Fix'),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
