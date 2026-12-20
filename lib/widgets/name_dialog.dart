/// One text field in a dialog: a group's name, a contact's saved name,
/// what went wrong for a report.
/// Pops the trimmed text, or null on Cancel.
library vartalap.widgets.name_dialog;

import 'package:flutter/material.dart';
import 'package:vartalap/services/chat_service.dart';
import 'package:vartalap_store/vartalap_store.dart';

/// Asks what to call [contact] and keeps it in Vartalap (decision 153).
/// Left empty, they go by their own name again. False on Cancel.
Future<bool> editContactName(
  BuildContext context,
  ChatService chatService,
  ContactRow contact,
) async {
  final saved = contact.contactBookName;
  final name = await showDialog<String>(
    context: context,
    builder: (_) => NameDialog(
      title: saved == null ? 'Save contact' : 'Edit name',
      initial: saved ?? contact.displayName ?? '',
      maxLength: 50,
      hint: contact.ownLabel,
    ),
  );
  if (name == null) return false;
  await chatService.saveContactName(contact.userId, name);
  return true;
}

/// Owns its controller, so the closing animation never sees it
/// disposed (the dialog outlives the `showDialog` future).
class NameDialog extends StatefulWidget {
  final String title;
  final String initial;
  final int maxLength;
  final String? hint;

  /// The confirming button, and the one that pops null.
  final String action;
  final String cancel;

  /// More than one: a description in sentences, not a name.
  final int lines;

  const NameDialog({
    super.key,
    required this.title,
    this.initial = '',
    this.maxLength = 100,
    this.hint,
    this.action = 'Save',
    this.cancel = 'Cancel',
    this.lines = 1,
  });

  @override
  State<NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<NameDialog> {
  late final _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(widget.title),
        content: TextField(
          controller: _controller,
          autofocus: true,
          maxLength: widget.maxLength,
          maxLines: widget.lines,
          textCapitalization: widget.lines > 1
              ? TextCapitalization.sentences
              : TextCapitalization.words,
          decoration: InputDecoration(hintText: widget.hint),
          onSubmitted: (v) => Navigator.of(context).pop(v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(widget.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(_controller.text.trim()),
            child: Text(widget.action),
          ),
        ],
      );
}
