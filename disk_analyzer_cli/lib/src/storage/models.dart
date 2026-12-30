/// Data models for disk scanner entries.
class ScanRecord {
  final int id;
  final String rootPath;
  final DateTime scannedAt;

  /// Bytes allocated by everything the scan found, counting shared data once.
  final int totalSize;
  final int fileCount;
  final int dirCount;
  final String status; // 'complete', 'interrupted'

  /// Hard links and clones that were found but not counted again, and the
  /// bytes they would have added.
  final int duplicateFiles;
  final int duplicateBytes;

  /// Folders that could not be read.
  final int unreadableDirs;

  /// Set when a whole volume was scanned: bytes used on it according to the
  /// file system.
  final int? volumeUsed;

  /// Bytes used by other volumes that share the same disk space.
  final Map<String, int> otherVolumes;

  /// Local snapshots, which keep deleted files on the disk.
  final int snapshots;

  ScanRecord({
    required this.id,
    required this.rootPath,
    required this.scannedAt,
    required this.totalSize,
    this.fileCount = 0,
    this.dirCount = 0,
    this.status = 'complete',
    this.duplicateFiles = 0,
    this.duplicateBytes = 0,
    this.unreadableDirs = 0,
    this.volumeUsed,
    this.otherVolumes = const {},
    this.snapshots = 0,
  });

  bool get isComplete => status == 'complete';
  bool get isPartial => status != 'complete';

  /// Space that is in use on the scanned volume although no readable file
  /// accounts for it. Null when only a part of a volume was scanned.
  int? get hiddenSize {
    final used = volumeUsed;
    if (used == null) return null;
    return used > totalSize ? used - totalSize : 0;
  }
}

class FileEntry {
  final String path;
  final bool isDirectory;

  /// Allocated bytes. Zero for a duplicate, see [isDuplicate].
  final int size;
  final int depth;
  final String? parentPath;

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

  /// Derived from [path] — not stored in the database.
  String get name {
    final idx = path.lastIndexOf('/');
    return idx < 0 ? path : path.substring(idx + 1);
  }

  FileEntry({
    required this.path,
    required this.isDirectory,
    required this.size,
    required this.depth,
    this.parentPath,
    this.isDuplicate = false,
    this.isUnreadable = false,
    this.isCollapsed = false,
    this.fileCount = 0,
    this.dirCount = 0,
  });
}
