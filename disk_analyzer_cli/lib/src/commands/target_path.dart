import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;

import '../storage/database.dart';
import '../storage/models.dart';

/// The path given on the command line, or else the current directory.
String targetPathOf(ArgResults arguments) =>
    resolveTargetPath(arguments.rest.firstOrNull ?? Directory.current.path);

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

/// The scan that [path] is part of, or null after telling how to get one.
ScanRecord? findScanOrExplain(DiskDatabase db, String path) {
  final scan = db.findScanContaining(path);
  if (scan == null) {
    stderr
      ..writeln('No cached scan data found for: $path')
      ..writeln('Run `disk_analyzer_cli scan $path` first.');
  }
  return scan;
}
