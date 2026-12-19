import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// Stage the unmodified license and component notices beside the executable.
/// Windows checkouts may use CRLF, so compare canonical line endings.
void bundleLicenses(Directory root, Directory bundle) {
  final inventory = File(p.join(root.path, 'tool', 'license_inventory.json'));
  final hashes =
      jsonDecode(inventory.readAsStringSync()) as Map<String, dynamic>;
  for (final name in [...hashes.keys, 'NOTICE.md']) {
    if (!p.posix.isRelative(name) || name.split('/').contains('..')) {
      throw FormatException('Invalid notice path', name);
    }
    final file = File(p.join(root.path, name));
    final content = file.readAsStringSync().replaceAll('\r\n', '\n');
    final digest = sha256.convert(utf8.encode(content)).toString();
    if (hashes.containsKey(name) && digest != hashes[name]) {
      throw StateError('Check the changed license or notice in $name');
    }
    final copy = File(p.join(bundle.path, 'licenses', name));
    copy.parent.createSync(recursive: true);
    file.copySync(copy.path);
  }
}

void main(List<String> arguments) {
  final root = File.fromUri(Platform.script).parent.parent;
  bundleLicenses(root, Directory(arguments.single));
}
