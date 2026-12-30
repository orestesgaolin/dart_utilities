import 'dart:io';

import 'package:path/path.dart' as p;

/// The path under which [path] is stored in the cache.
///
/// Scans are stored without symbolic links in their path, so `/tmp` has to be
/// looked up as `/private/tmp` on macOS.
String resolveTargetPath(String path) {
  final absolute = p.canonicalize(path);
  try {
    return Directory(absolute).resolveSymbolicLinksSync();
  } on FileSystemException {
    return absolute; // Deleted since it was scanned.
  }
}
