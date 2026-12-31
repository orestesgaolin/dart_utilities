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
  final directory = Directory(path);
  if (!directory.existsSync()) {
    throw ArgumentError('Directory does not exist: $path');
  }
  final target = directory.resolveSymbolicLinksSync();

  final parent = scanId != null
      ? db.getScan(scanId)
      : db.findScanContaining(target);
  final isMerging =
      parent != null &&
      parent.rootPath != target &&
      // A followed link leads out of the scan.
      isWithin(parent.rootPath, target) &&
      !_crossesMountPoint(parent.rootPath, target);

  if (!isMerging) {
    final tree = await scanner.scan(target, onProgress: onProgress);
    final savedId = db.saveScan(
      tree,
      volume: await VolumeUsage.ofRoot(target),
    );
    return CachedScan(
      scan: db.getScan(savedId)!,
      scannedPath: target,
      tree: tree,
    );
  }

  final scannedPath = db.attachPointFor(parent.id, target);
  onMerge?.call(parent, scannedPath);
  final tree = await scanner.scan(scannedPath, onProgress: onProgress);
  db.replaceSubtree(parent.id, tree);
  final volume = await VolumeUsage.ofRoot(parent.rootPath);
  if (volume != null) db.updateVolumeUsage(parent.id, volume);
  return CachedScan(
    scan: db.getScan(parent.id)!,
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
