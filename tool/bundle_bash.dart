import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// Package the tested Windows helper, its matching source and its notices.
/// The installer only carries the archive. The user chooses whether to use it.
void bundleBash(Directory source, Directory bundle) {
  final output = Directory(p.join(bundle.path, 'bash-exe'))
    ..createSync(recursive: true);
  File file(String name) => File(p.join(source.path, name));
  File destination(String name) => File(p.join(output.path, name));
  final version = RegExp(
    r'^version = "([0-9]+\.[0-9]+\.[0-9]+)"',
    multiLine: true,
  ).firstMatch(file('Cargo.toml').readAsStringSync())?.group(1);
  if (version == null) throw StateError('Missing Bash version');
  final bytes = file('bash.exe').readAsBytesSync();
  if (bytes.isEmpty) throw StateError('Missing Bash executable');
  final packed = GZipCodec(level: 9).encode(bytes);
  destination('bash.exe.gz').writeAsBytesSync(packed);
  for (final name in ['LICENSE', 'LICENSE-MIT', 'README.md', 'source.tar.gz']) {
    file(name).copySync(destination(name).path);
  }
  destination('manifest.json').writeAsStringSync(
    jsonEncode({
      'version': version,
      'sha256': sha256.convert(packed).toString(),
      'size': packed.length,
      'unpacked': bytes.length,
    }),
  );
}
