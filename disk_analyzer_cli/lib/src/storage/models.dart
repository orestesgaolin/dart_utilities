import '../scanner/volume_usage.dart';

/// A stored scan.
class ScanRecord {
  final int id;
  final String rootPath;
  final DateTime scannedAt;

  /// Bytes allocated by everything the scan found, counting shared data once.
  final int totalSize;
  final int fileCount;
  final int dirCount;

  /// The scan was stopped before it saw everything.
  final bool isPartial;

  /// Hard links and clones that were found but not counted again, and the
  /// bytes they would have added.
  final int duplicateFiles;
  final int duplicateBytes;

  /// Folders that could not be read.
  final int unreadableDirs;

  /// Set when a whole volume was scanned.
  final VolumeUsage? volume;

  ScanRecord({
    required this.id,
    required this.rootPath,
    required this.scannedAt,
    required this.totalSize,
    required this.fileCount,
    required this.dirCount,
    required this.isPartial,
    required this.duplicateFiles,
    required this.duplicateBytes,
    required this.unreadableDirs,
    required this.volume,
  });

  /// Space that is in use on the scanned volume although no readable file
  /// accounts for it. Null when only a part of a volume was scanned.
  int? get hiddenSize {
    final used = volume?.used;
    if (used == null) return null;
    return used > totalSize ? used - totalSize : 0;
  }
}

class FileEntry {
  final String path;
  final bool isDirectory;

  /// Allocated bytes. Zero for a duplicate, see [isDuplicate].
  final int size;

  /// The data of this file is already counted under another path, because it
  /// is a hard link or an APFS clone.
  final bool isDuplicate;

  /// A folder that could not be read, so its size is unknown.
  final bool isUnreadable;

  /// A folder of which only the total size is stored.
  final bool isCollapsed;

  /// Everything below a folder.
  final int fileCount;
  final int dirCount;

  String get name {
    final idx = path.lastIndexOf('/');
    return idx < 0 ? path : path.substring(idx + 1);
  }

  FileEntry({
    required this.path,
    required this.isDirectory,
    required this.size,
    this.isDuplicate = false,
    this.isUnreadable = false,
    this.isCollapsed = false,
    this.fileCount = 0,
    this.dirCount = 0,
  });
}
