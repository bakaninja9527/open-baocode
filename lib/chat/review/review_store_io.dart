import 'dart:io';

import 'package:bao_remote/local.dart';
import 'package:path/path.dart' as p;

import '../../platform/data_dir.dart';

export 'package:bao_remote/local.dart' show BlobReviewStore;

/// Not under `flutter test`, where no test should keep files on its own.
bool get reviewSupported => !Platform.environment.containsKey('FLUTTER_TEST');

/// This machine's store, in the data folder's `checkpoints/`.
Future<ReviewStore?> openReviewStore() async {
  if (!reviewSupported) return null;
  return BlobReviewStore.open(DataDirectory.current.checkpointsDir);
}

/// The bytes this machine's checkpoints take up (none under test).
Future<int> checkpointsSize() async {
  if (!reviewSupported) return 0;
  return BlobReviewStore.sizeOf(DataDirectory.current.checkpointsDir);
}

/// Deletes this machine's checkpoints but for the open conversations'.
Future<void> clearCheckpoints() async {
  if (!reviewSupported) return;
  await BlobReviewStore.clear(DataDirectory.current.checkpointsDir);
}

/// [path] with its links resolved, where that is another path (macOS's
/// `/tmp`, a folder opened through a link); null where it is not.
Future<String?> realPathOf(String path) async {
  try {
    final real = await Directory(path).resolveSymbolicLinks();
    return p.equals(real, path) ? null : real;
  } on FileSystemException {
    return null;
  }
}

/// Do not offer a linked directory's files as project evidence. Missing
/// components are possible for deletions, including a deleted parent.
Future<bool> journalLocalPath(String root, String path) async {
  if (!p.isWithin(root, path)) return false;
  try {
    final realRoot = await Directory(root).resolveSymbolicLinks();
    var at = root;
    for (final part in p.split(p.relative(path, from: root))) {
      at = p.join(at, part);
      final kind = await FileSystemEntity.type(at, followLinks: false);
      if (kind == FileSystemEntityType.notFound) return true;
      if (kind == FileSystemEntityType.link) return false;
      if (kind == FileSystemEntityType.directory) {
        if (p.equals(at, path)) return false;
        final resolved = await Directory(at).resolveSymbolicLinks();
        if (!p.isWithin(realRoot, resolved)) return false;
      } else if (kind != FileSystemEntityType.file || !p.equals(at, path)) {
        return false;
      }
    }
    return true;
  } on FileSystemException {
    return false;
  }
}

Future<bool> journalSmallFile(String path) async =>
    (await File(path).stat()).size <= 512 * 1024;
