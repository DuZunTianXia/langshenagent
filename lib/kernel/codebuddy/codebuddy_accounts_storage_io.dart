import 'dart:io';

import 'package:path/path.dart' as p;

import '../../platform/data_dir.dart';

File _storeFile() =>
    File(p.join(DataDirectory.current.path, 'codebuddy_accounts.json'));

String? readCodeBuddyAccountsRaw() {
  try {
    final file = _storeFile();
    if (!file.existsSync()) return null;
    return file.readAsStringSync();
  } on Object {
    return null;
  }
}

void writeCodeBuddyAccountsRaw(String content) {
  try {
    final file = _storeFile();
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(content);
  } on Object {
    // Best-effort local persistence.
  }
}

String? isolatedHomeDirFor(String? accountId) {
  try {
    final folder = accountId == null
        ? 'default'
        : accountId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    final home = Directory(
      p.join(DataDirectory.current.path, 'codebuddy', 'accounts', folder),
    );
    Directory(p.join(home.path, '.codebuddy')).createSync(recursive: true);
    return home.path;
  } on Object {
    return null;
  }
}
