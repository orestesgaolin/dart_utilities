import 'dart:io';

import '../paths.dart';
import '../storage/database.dart';
import '../storage/models.dart';
import 'directory_lister.dart';
import 'disk_scanner.dart';
import 'scan_tree.dart';
import 'volume_usage.dart';

/// Outcome of [scanIntoCache].
class CachedScan {
  /// The scan that now contains the result.
  final ScanRecord scan;

  /// The directory that was scanned. This is a folder above the requested one
  /// when the cache had no details to merge the requested one into.
  final String scannedPath;

  final ScanTree tree;

  CachedScan({
    required this.scan,
    required this.scannedPath,
    required this.tree,
  });

  bool get isMerged => scan.rootPath != scannedPath;
}

/// Scans [path] and stores the result.
///
/// When the cache already has a scan of a folder above, on the same volume,
/// only the scanned part of it is replaced. Otherwise [path] becomes the root
/// of a new scan. [scanId] picks the scan to update if there are several.
Future<CachedScan> scanIntoCache(
  DiskDatabase db,
  String path,
  DiskScanner scanner, {
  int? scanId,
  ScanProgressCallback? onProgress,
  void Function(ScanRecord parent, String scannedPath)? onMerge,
}) async {
  final target = Directory(path).resolveSymbolicLinksSync();
  final parent = scanId != null
      ? db.getScan(scanId)
      : db.findScanContaining(target);
  final isMerging =
      parent != null &&
      parent.rootPath != target &&
      // A followed link leads out of the scan.
      isWithin(parent.rootPath, target) &&
      !_crossesMountPoint(parent.rootPath, target);

  final scannedPath = isMerging ? db.attachPointFor(parent.id, target) : target;
  if (isMerging) onMerge?.call(parent, scannedPath);

  final tree = await scanner.scan(scannedPath, onProgress: onProgress);
  final int savedId;
  if (isMerging) {
    savedId = parent.id;
    final volume = await VolumeUsage.ofRoot(parent.rootPath);
    db.replaceSubtree(savedId, tree, volume: volume);
  } else {
    savedId = db.saveScan(tree, volume: await VolumeUsage.ofRoot(target));
  }
  return CachedScan(
    scan: db.getScan(savedId)!,
    scannedPath: scannedPath,
    tree: tree,
  );
}

/// Whether a scan of [root] leaves out [path], because another file system is
/// mounted there or on the way to it.
bool _crossesMountPoint(String root, String path) {
  final lister = DirectoryLister();
  try {
    var parent = root;
    for (final name in namesBelow(root, path)) {
      var isMountPoint = false;
      lister.list(parent, (entry) {
        if (entry.isMountPoint && entry.name == name) isMountPoint = true;
      });
      if (isMountPoint) return true;
      parent = joinPath(parent, name);
    }
    return false;
  } finally {
    lister.dispose();
  }
}
