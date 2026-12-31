import 'dart:isolate';

import '../storage/database.dart';
import 'cached_scan.dart';
import 'disk_scanner.dart';

typedef ScanTotals = ({int size, int fileCount});

/// Runs [scanIntoCache] in another isolate, with its own connection to the
/// cache, so that the UI can go on reading while the result is written.
Future<ScanTotals> scanInBackground({
  required String dbPath,
  required String targetPath,
  required int scanId,
  required List<String> collapsedDirs,
  required ScanProgressCallback onProgress,
}) async {
  final progress = ReceivePort();
  progress.listen((message) => onProgress(message as ScanProgress));
  try {
    return await _scan(
      dbPath,
      targetPath,
      scanId,
      collapsedDirs,
      progress.sendPort,
    );
  } finally {
    progress.close();
  }
}

/// Separate from [scanInBackground], because the closure is sent to the other
/// isolate with everything in its scope, and callbacks cannot be sent.
Future<ScanTotals> _scan(
  String dbPath,
  String targetPath,
  int scanId,
  List<String> collapsedDirs,
  SendPort progress,
) => Isolate.run(() async {
  final db = DiskDatabase.open(dbPath);
  try {
    final result = await scanIntoCache(
      db,
      targetPath,
      DiskScanner(collapsedDirs: collapsedDirs),
      scanId: scanId,
      onProgress: progress.send,
    );
    return (size: result.tree.totalSize, fileCount: result.tree.fileCount);
  } finally {
    db.close();
  }
});
