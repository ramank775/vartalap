/// A photo, video or file encrypted before it leaves the phone, and opened again
/// (decisions 188 and 190): by the Rust core, or in Dart where there is none or
/// it will not. The bytes are the same either way. Each takes as long as the file
/// is big: call them in an isolate.
library vartalap.services.attachment_files;

import 'dart:convert';
import 'dart:typed_data';

import 'package:vartalap_core/vartalap_core.dart';
import 'package:vartalap_crypto/vartalap_crypto.dart';

/// [sealAttachmentFile].
({Uint8List key, Uint8List md5}) sealFile(String plain, String out) {
  try {
    final said = Core.now({
      'seal': {'from': plain, 'to': out}
    });
    return (
      key: base64Decode(said['key'] as String),
      md5: base64Decode(said['md5'] as String)
    );
  } catch (e) {
    print('Attachment: in Dart, the core says: $e');
    return sealAttachmentFile(plain, out);
  }
}

/// [openSealedAttachmentFile]. It says what is wrong with a file, if the core
/// would not open it.
void openSealedFile(Uint8List key, String sealed, String out) {
  try {
    Core.now({
      'unseal': {'key': base64Encode(key), 'from': sealed, 'to': out}
    });
  } catch (e) {
    print('Attachment: in Dart, the core says: $e');
    openSealedAttachmentFile(key, sealed, out);
  }
}

/// [attachmentFileKey].
Uint8List fileKey(String plain) {
  try {
    return base64Decode(Core.now({'keyOf': plain})['key'] as String);
  } catch (e) {
    print('Attachment: in Dart, the core says: $e');
    return attachmentFileKey(plain);
  }
}
