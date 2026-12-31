import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../paths.dart';
import '../scanner/directory_lister.dart';
import '../scanner/scan_tree.dart';
import '../scanner/volume_usage.dart';
import 'file_list.dart';
import 'models.dart';

/// SQLite cache of disk scans.
///
/// There is one row per directory, holding the directory's own name and the
/// packed list of its files (see [FileListBuilder]). Rows are clustered by
/// parent, so listing a folder is a single range read and no index is needed.
/// Paths are never stored: they follow from walking down from the scan root.
class DiskDatabase {
  static const _schemaVersion = 2;

  final Database _db;
  final String dbPath;

  /// Size of a cache in an outdated format that [open] has just discarded.
  final int discardedBytes;

  final PreparedStatement _selectOwner;
  final PreparedStatement _insertOwner;

  DiskDatabase._(this._db, this.dbPath, this.discardedBytes)
    : _selectOwner = _db.prepare(
        'SELECT dir_id FROM share_owners '
        'WHERE scan_id = ? AND device = ? AND share_id = ?',
      ),
      _insertOwner = _db.prepare(
        'INSERT OR REPLACE INTO share_owners VALUES (?, ?, ?, ?)',
      );

  /// Opens or creates the cache, by default in the home directory.
  ///
  /// Writes give up after [busyTimeout] when another process is writing.
  factory DiskDatabase.open([
    String? path,
    Duration busyTimeout = const Duration(seconds: 5),
  ]) {
    final dbPath = path ?? _defaultDbPath();
    Directory(p.dirname(dbPath)).createSync(recursive: true);

    var db = sqlite3.open(dbPath);
    var discardedBytes = 0;
    final version = db.userVersion;
    final isOutdated =
        version < _schemaVersion &&
        db.select('SELECT 1 FROM sqlite_master LIMIT 1').isNotEmpty;
    if (isOutdated) {
      // Older versions stored full paths several times per file. Converting
      // gigabytes of that takes longer than scanning again.
      db.close();
      for (final suffix in ['', '-wal', '-shm']) {
        final file = File('$dbPath$suffix');
        if (!file.existsSync()) continue;
        discardedBytes += file.lengthSync();
        file.deleteSync();
      }
      db = sqlite3.open(dbPath);
    }

    db
      ..execute('PRAGMA busy_timeout = ${busyTimeout.inMilliseconds}')
      ..execute('PRAGMA journal_mode = WAL')
      ..execute('PRAGMA synchronous = NORMAL');
    if (db.userVersion < _schemaVersion) _createSchema(db);
    return DiskDatabase._(db, dbPath, discardedBytes);
  }

  static String _defaultDbPath() {
    final home =
        Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        '.';
    return p.join(home, '.disk_cleaner', 'cache.db');
  }

  static void _createSchema(Database db) {
    db.execute('''
      BEGIN IMMEDIATE;
      CREATE TABLE IF NOT EXISTS scans (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        root_path TEXT NOT NULL,
        scanned_at TEXT NOT NULL,
        status TEXT NOT NULL,
        next_dir_id INTEGER NOT NULL,
        duplicate_files INTEGER NOT NULL,
        duplicate_bytes INTEGER NOT NULL,
        unreadable_dirs INTEGER NOT NULL,
        volume_used INTEGER,
        other_volumes TEXT,
        snapshots INTEGER NOT NULL DEFAULT 0
      );
      -- The root directory of a scan has parent 0. Sizes and counts include
      -- everything below a directory.
      CREATE TABLE IF NOT EXISTS dirs (
        scan_id INTEGER NOT NULL,
        parent_id INTEGER NOT NULL,
        id INTEGER NOT NULL,
        name TEXT NOT NULL,
        size INTEGER NOT NULL,
        file_count INTEGER NOT NULL,
        dir_count INTEGER NOT NULL,
        flags INTEGER NOT NULL,
        files BLOB,
        PRIMARY KEY (scan_id, parent_id, id)
      ) WITHOUT ROWID;
      -- Which directory is charged for data that has several names.
      CREATE TABLE IF NOT EXISTS share_owners (
        scan_id INTEGER NOT NULL,
        device INTEGER NOT NULL,
        share_id INTEGER NOT NULL,
        dir_id INTEGER NOT NULL,
        PRIMARY KEY (scan_id, device, share_id)
      ) WITHOUT ROWID;
      PRAGMA user_version = $_schemaVersion;
      COMMIT;
    ''');
  }

  // Scans

  static const _selectScans = '''
    SELECT s.*, d.size, d.file_count, d.dir_count
    FROM scans s JOIN dirs d ON d.scan_id = s.id AND d.parent_id = 0
  ''';

  List<ScanRecord> getAllScans() => _db
      .select('$_selectScans ORDER BY s.scanned_at DESC')
      .map(_toScan)
      .toList();

  ScanRecord? getScan(int scanId) =>
      _db.select('$_selectScans WHERE s.id = ?', [scanId]).map(_toScan)
          .firstOrNull;

  ScanRecord? getLatestScan(String rootPath) =>
      getAllScans().where((scan) => scan.rootPath == rootPath).firstOrNull;

  /// The most specific scan that [path] is part of.
  ScanRecord? findScanContaining(String path) {
    ScanRecord? best;
    for (final scan in getAllScans()) {
      if (!isWithin(scan.rootPath, path)) continue;
      if (best == null || scan.rootPath.length > best.rootPath.length) {
        best = scan;
      }
    }
    return best;
  }

  static ScanRecord _toScan(Row row) => ScanRecord(
    id: row['id'] as int,
    rootPath: row['root_path'] as String,
    scannedAt: DateTime.parse(row['scanned_at'] as String),
    status: row['status'] as String,
    totalSize: row['size'] as int,
    fileCount: row['file_count'] as int,
    dirCount: row['dir_count'] as int,
    duplicateFiles: row['duplicate_files'] as int,
    duplicateBytes: row['duplicate_bytes'] as int,
    unreadableDirs: row['unreadable_dirs'] as int,
    volumeUsed: row['volume_used'] as int?,
    otherVolumes: (jsonDecode(row['other_volumes'] as String? ?? '{}') as Map)
        .cast<String, int>(),
    snapshots: row['snapshots'] as int,
  );

  /// Stores a complete scan and removes earlier scans that it supersedes:
  /// those of the same directory and of directories it covers in detail.
  ///
  /// Everything happens in one transaction: if it fails or the process dies,
  /// the earlier scan is still there.
  int saveScan(ScanTree tree, {VolumeUsage? volume}) {
    tree.finish();
    return _transaction(() {
      final replaced = _db.select('SELECT id FROM scans WHERE root_path = ?', [
        tree.rootPath,
      ]);
      for (final row in replaced) {
        _deleteScanRows(row['id'] as int);
      }
      _db.execute(
        'INSERT INTO scans (root_path, scanned_at, status, next_dir_id, '
        'duplicate_files, duplicate_bytes, unreadable_dirs) '
        'VALUES (?, ?, ?, 1, ?, ?, ?)',
        [
          tree.rootPath,
          DateTime.now().toIso8601String(),
          tree.isPartial ? 'interrupted' : 'complete',
          tree.duplicateFiles,
          tree.duplicateBytes,
          tree.unreadableDirs,
        ],
      );
      final scanId = _db.lastInsertRowId;
      _insertTree(scanId, tree, parentId: 0);
      if (volume != null) updateVolumeUsage(scanId, volume);
      if (!tree.isPartial) {
        for (final scan in getAllScans()) {
          if (scan.id == scanId) continue;
          final covered = _resolve(scanId, scan.rootPath)?.last;
          if (covered != null && !covered.isCollapsed) _deleteScanRows(scan.id);
        }
      }
      return scanId;
    });
  }

  void updateVolumeUsage(int scanId, VolumeUsage volume) => _db.execute(
    'UPDATE scans SET volume_used = ?, other_volumes = ?, snapshots = ? '
    'WHERE id = ?',
    [
      volume.used,
      jsonEncode(volume.otherVolumes),
      volume.snapshots,
      scanId,
    ],
  );

  /// Replaces the directory [tree] was scanned from within an existing scan,
  /// and updates the sizes of all directories above it.
  ///
  /// The parent of the directory has to be part of the scan. Use
  /// [attachPointFor] to find out what can be replaced.
  void replaceSubtree(int scanId, ScanTree tree) {
    _transaction(() {
      final parents = _resolve(scanId, p.dirname(tree.rootPath));
      if (parents == null) {
        throw StateError('${tree.rootPath} is not part of scan $scanId');
      }
      final name = p.basename(tree.rootPath);
      final old = _child(scanId, parents.last.id, name);
      if (old != null) _deleteTrees(scanId, [old]);
      tree.finish(isOwnedElsewhere: (key) => _ownerOf(scanId, key) != null);

      _insertTree(scanId, tree, parentId: parents.last.id, name: name);
      _addToAll(
        scanId,
        parents,
        size: tree.totalSize - (old?.size ?? 0),
        files: tree.fileCount - (old?.fileCount ?? 0),
        dirs: tree.dirCount - (old?.dirCount ?? 0) + (old == null ? 1 : 0),
      );
      _db.execute(
        "UPDATE scans SET scanned_at = ?, status = iif(?, 'interrupted', "
        'status) WHERE id = ?',
        [DateTime.now().toIso8601String(), tree.isPartial ? 1 : 0, scanId],
      );
    });
  }

  /// The directory that has to be scanned to bring [path] into a scan.
  ///
  /// Usually [path] itself. When the scan does not know its parent, or only
  /// stored the total of a folder above it, that is where scanning starts.
  String attachPointFor(int scanId, String path) {
    final root = getScan(scanId)!.rootPath;
    var parent = _root(scanId);
    var current = root;
    for (final name in namesBelow(root, path)) {
      if (parent == null || parent.isCollapsed) return current;
      current = p.join(current, name);
      parent = _child(scanId, parent.id, name);
    }
    return current;
  }

  void _insertTree(
    int scanId,
    ScanTree tree, {
    required int parentId,
    String? name,
  }) {
    final firstId =
        _db.select('SELECT next_dir_id FROM scans WHERE id = ?', [scanId])
                .first['next_dir_id']
            as int;
    final insert = _db.prepare(
      'INSERT INTO dirs (scan_id, parent_id, id, name, size, file_count, '
      'dir_count, flags, files) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
    );
    for (final dir in tree.rowsByParent) {
      insert.execute([
        scanId,
        dir == 0 ? parentId : firstId + tree.parentOf(dir),
        firstId + dir,
        dir == 0 ? name ?? tree.rootPath : tree.names[dir],
        tree.sizeOf(dir),
        tree.fileCountOf(dir),
        tree.dirCountOf(dir),
        tree.flagsOf(dir),
        tree.packedFiles[dir],
      ]);
    }
    insert.close();

    final owners = tree.shareOwners.entries.toList()
      ..sort((a, b) {
        final byDevice = a.key.device.compareTo(b.key.device);
        return byDevice != 0 ? byDevice : a.key.id.compareTo(b.key.id);
      });
    for (final owner in owners) {
      _setOwner(scanId, owner.key, firstId + owner.value);
    }

    _db.execute('UPDATE scans SET next_dir_id = ? WHERE id = ?', [
      firstId + tree.length,
      scanId,
    ]);
  }

  // Entries

  /// The direct children of a directory, folders first.
  List<FileEntry> queryEntries({
    required int scanId,
    required String parentPath,
    bool directoriesOnly = false,
    String sortBy = 'size',
    bool descending = true,
    int? limit,
    int minSize = 0,
  }) {
    final chain = _resolve(scanId, parentPath);
    if (chain == null) return const [];
    final parent = chain.last;
    final depth = chain.length;

    int compare(FileEntry a, FileEntry b) {
      final byName = a.name.compareTo(b.name);
      if (sortBy == 'name') return byName;
      final bySize = a.size.compareTo(b.size);
      if (bySize == 0) return byName;
      return descending ? -bySize : bySize;
    }

    final dirs = [
      for (final row in _db.select(
        'SELECT $_dirColumns FROM dirs '
        'WHERE scan_id = ? AND parent_id = ? AND size >= ?',
        [scanId, parent.id, minSize],
      ))
        _DirRow(row).toEntry(parentPath, depth),
    ]..sort(compare);
    if (directoriesOnly) return limit == null ? dirs : dirs.take(limit).toList();

    final files = [
      for (final file in FileListBuilder.unpack(_filesOf(scanId, parent)))
        if (file.size >= minSize)
          FileEntry(
            path: joinPath(parentPath, file.name),
            isDirectory: false,
            size: file.size,
            depth: depth,
            parentPath: parentPath,
            isDuplicate: file.isDuplicate,
          ),
    ]..sort(compare);
    final entries = dirs.followedBy(files);
    return (limit == null ? entries : entries.take(limit)).toList();
  }

  /// A single file or directory.
  FileEntry? getEntry(int scanId, String path) {
    final chain = _resolve(scanId, path);
    if (chain != null) {
      final parentPath = chain.length == 1 ? null : p.dirname(path);
      return chain.last.toEntry(parentPath, chain.length - 1, path: path);
    }
    return queryEntries(scanId: scanId, parentPath: p.dirname(path))
        .where((entry) => entry.path == path)
        .firstOrNull;
  }

  // Changes on disk

  /// Compares a stored directory with what is on the disk right now.
  ///
  /// Files that were added, changed or deleted and folders that were deleted
  /// are updated along with the sizes of all directories above. Folders the
  /// scan does not know are only returned, since their size takes a scan.
  DirectoryChanges refreshDirectory(
    int scanId,
    String path,
    DirectoryLister lister,
  ) {
    final files = <({String name, int size, int device, int shareId})>[];
    final folders = <String>{};
    final links = <String>{};
    var overhead = 0;
    final isReadable = lister.list(path, (entry) {
      if (entry.kind == EntryKind.self || entry.kind == EntryKind.link) {
        overhead += entry.allocatedSize;
      }
      if (entry.kind == EntryKind.link) links.add(entry.name);
      if (entry.kind == EntryKind.directory && !entry.isMountPoint) {
        folders.add(entry.name);
      } else if (entry.kind == EntryKind.file) {
        files.add((
          name: entry.name,
          size: entry.allocatedSize,
          device: entry.device,
          shareId: entry.shareId,
        ));
      }
    });
    if (!isReadable) return const DirectoryChanges();

    List<FileEntry> toEntries() => [
      for (final file in files)
        FileEntry(
          path: joinPath(path, file.name),
          isDirectory: false,
          size: file.size,
          depth: 0,
          parentPath: path,
        ),
    ];

    final chain = _resolve(scanId, path);
    final dir = chain?.last;
    // The total of a collapsed folder already includes these files.
    if (dir == null || dir.isCollapsed) {
      return DirectoryChanges(unknownFolders: folders, unsavedFiles: toEntries());
    }

    final storedFolders = {
      for (final row in _db.select(
        'SELECT $_dirColumns FROM dirs WHERE scan_id = ? AND parent_id = ?',
        [scanId, dir.id],
      ))
        row['name'] as String: _DirRow(row),
    };
    final deletedFolders = [
      for (final folder in storedFolders.values)
        if (!folders.contains(folder.name) &&
            !(folder.isFollowedLink && links.contains(folder.name)))
          folder,
    ];
    final unknownFolders = folders.difference(storedFolders.keys.toSet());

    final storedFiles = FileListBuilder.unpack(_filesOf(scanId, dir));
    final (:current, :owned, :hasNewOwned) = _settle(scanId, dir.id, files);

    // What the folder itself and its symbolic links take on some systems.
    var storedOverhead = dir.size;
    for (final folder in storedFolders.values) {
      storedOverhead -= folder.size;
    }
    for (final file in storedFiles) {
      storedOverhead -= file.size;
    }
    if (deletedFolders.isEmpty &&
        overhead == storedOverhead &&
        !hasNewOwned &&
        _sameFiles(storedFiles, current)) {
      return DirectoryChanges(unknownFolders: unknownFolders);
    }

    try {
      _transaction(() {
        final builder = FileListBuilder();
        for (final file in current) {
          final name = utf8.encode(file.name);
          builder.add(
            name,
            0,
            name.length,
            size: file.size,
            isDuplicate: file.isDuplicate,
          );
        }
        _db.execute(
          'UPDATE dirs SET files = ? '
          'WHERE scan_id = ? AND parent_id = ? AND id = ?',
          [builder.takePacked(), scanId, dir.parentId, dir.id],
        );
        var size = overhead - storedOverhead;
        var fileCount = current.length - storedFiles.length;
        var dirCount = 0;
        for (final file in current) {
          size += file.size;
        }
        for (final file in storedFiles) {
          size -= file.size;
        }
        _deleteTrees(scanId, deletedFolders);
        _db.execute(
          'DELETE FROM share_owners WHERE scan_id = ? AND dir_id = ?',
          [scanId, dir.id],
        );
        for (final key in owned) {
          _setOwner(scanId, key, dir.id);
        }
        for (final folder in deletedFolders) {
          size -= folder.size;
          fileCount -= folder.fileCount;
          dirCount -= folder.dirCount + 1;
        }
        _addToAll(
          scanId,
          chain!,
          size: size,
          files: fileCount,
          dirs: dirCount,
        );
      });
    } on SqliteException {
      // Another process is writing. The next refresh catches up.
    }
    return DirectoryChanges(unknownFolders: unknownFolders);
  }

  /// Decides which of the [files] in directory [dirId] add to its size, and
  /// which shared data that directory is charged for.
  ({List<PackedFile> current, Set<ShareKey> owned, bool hasNewOwned}) _settle(
    int scanId,
    int dirId,
    List<({String name, int size, int device, int shareId})> files,
  ) {
    final current = <PackedFile>[];
    final owned = <ShareKey>{};
    var hasNewOwned = false;
    for (final file in files) {
      var isDuplicate = false;
      if (file.shareId != 0) {
        final key = (device: file.device, id: file.shareId);
        final owner = _ownerOf(scanId, key);
        isDuplicate = owner != null && owner != dirId || !owned.add(key);
        hasNewOwned |= owner == null;
      }
      current.add((
        name: file.name,
        size: isDuplicate ? 0 : file.size,
        isDuplicate: isDuplicate,
      ));
    }
    return (current: current, owned: owned, hasNewOwned: hasNewOwned);
  }

  /// The directory that is charged for data that may have several names.
  int? _ownerOf(int scanId, ShareKey key) =>
      _selectOwner.select([scanId, key.device, key.id]).firstOrNull?['dir_id']
          as int?;

  void _setOwner(int scanId, ShareKey key, int dirId) =>
      _insertOwner.execute([scanId, key.device, key.id, dirId]);

  static bool _sameFiles(List<PackedFile> a, List<PackedFile> b) {
    if (a.length != b.length) return false;
    final byName = {for (final file in a) file.name: file};
    return b.every((file) => byName[file.name] == file);
  }

  /// Forgets a file or directory that was deleted from the disk.
  void removePath(int scanId, String path) {
    final lister = DirectoryLister();
    refreshDirectory(scanId, p.dirname(path), lister);
    lister.dispose();
  }

  // Deleting scans

  void deleteScan(int scanId) {
    _transaction(() => _deleteScanRows(scanId));
    _db.execute('VACUUM');
  }

  void deleteScansForPath(String rootPath) {
    for (final scan in getAllScans()) {
      if (scan.rootPath == rootPath) deleteScan(scan.id);
    }
  }

  void deleteAll() {
    _transaction(() {
      _db
        ..execute('DELETE FROM dirs')
        ..execute('DELETE FROM share_owners')
        ..execute('DELETE FROM scans');
    });
    _db.execute('VACUUM');
  }

  void close() {
    _selectOwner.close();
    _insertOwner.close();
    _db.close();
  }

  void _deleteScanRows(int scanId) {
    // Deleting without a condition drops whole pages instead of rows.
    final isOnlyScan =
        _db.select('SELECT 1 FROM scans WHERE id <> ?', [scanId]).isEmpty;
    final condition = isOnlyScan ? '' : 'WHERE scan_id = $scanId';
    _db
      ..execute('DELETE FROM dirs $condition')
      ..execute('DELETE FROM share_owners $condition')
      ..execute('DELETE FROM scans WHERE id = ?', [scanId]);
  }

  /// Deletes sibling directories with everything below them, and with their
  /// claims on shared data.
  void _deleteTrees(int scanId, List<_DirRow> dirs) {
    if (dirs.isEmpty) return;
    // Without CROSS, SQLite reads all folders of the scan for every folder it
    // deletes.
    const tree = '''
      WITH RECURSIVE tree(id) AS (
        SELECT value FROM json_each(?2)
        UNION ALL
        SELECT d.id FROM tree CROSS JOIN dirs d
          ON d.scan_id = ?1 AND d.parent_id = tree.id
      )
    ''';
    final ids = jsonEncode([for (final dir in dirs) dir.id]);
    _db
      ..execute(
        '$tree DELETE FROM share_owners '
        'WHERE scan_id = ?1 AND dir_id IN (SELECT id FROM tree)',
        [scanId, ids],
      )
      ..execute(
        '$tree DELETE FROM dirs '
        'WHERE scan_id = ?1 AND parent_id IN (SELECT id FROM tree)',
        [scanId, ids],
      )
      ..execute(
        'DELETE FROM dirs WHERE scan_id = ? AND parent_id = ? '
        'AND id IN (SELECT value FROM json_each(?))',
        [scanId, dirs.first.parentId, ids],
      );
  }

  // Rows

  static const _dirColumns =
      'parent_id, id, name, size, file_count, dir_count, flags';

  /// The rows from the scan root down to the directory [path].
  List<_DirRow>? _resolve(int scanId, String path) {
    final root = _root(scanId);
    if (root == null || !isWithin(root.name, path)) return null;
    final chain = [root];
    for (final name in namesBelow(root.name, path)) {
      final child = _child(scanId, chain.last.id, name);
      if (child == null) return null;
      chain.add(child);
    }
    return chain;
  }

  _DirRow? _root(int scanId) => _db
      .select(
        'SELECT $_dirColumns FROM dirs WHERE scan_id = ? AND parent_id = 0',
        [scanId],
      )
      .map(_DirRow.new)
      .firstOrNull;

  _DirRow? _child(int scanId, int parentId, String name) => _db
      .select(
        'SELECT $_dirColumns FROM dirs '
        'WHERE scan_id = ? AND parent_id = ? AND name = ?',
        [scanId, parentId, name],
      )
      .map(_DirRow.new)
      .firstOrNull;

  Uint8List? _filesOf(int scanId, _DirRow dir) =>
      _db.select(
            'SELECT files FROM dirs '
            'WHERE scan_id = ? AND parent_id = ? AND id = ?',
            [scanId, dir.parentId, dir.id],
          ).first['files']
          as Uint8List?;

  void _addToAll(
    int scanId,
    List<_DirRow> chain, {
    required int size,
    required int files,
    required int dirs,
  }) {
    for (final dir in chain) {
      _db.execute(
        'UPDATE dirs SET size = size + ?, file_count = file_count + ?, '
        'dir_count = dir_count + ? '
        'WHERE scan_id = ? AND parent_id = ? AND id = ?',
        [size, files, dirs, scanId, dir.parentId, dir.id],
      );
    }
  }

  T _transaction<T>(T Function() body) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      final result = body();
      _db.execute('COMMIT');
      return result;
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }
}

/// What [DiskDatabase.refreshDirectory] found besides the changes it stored.
class DirectoryChanges {
  /// Names of folders on disk that are not part of the scan.
  final Set<String> unknownFolders;

  /// Files of a folder whose content is not stored individually.
  final List<FileEntry> unsavedFiles;

  const DirectoryChanges({
    this.unknownFolders = const {},
    this.unsavedFiles = const [],
  });
}

class _DirRow {
  final int parentId;
  final int id;
  final String name;
  final int size;
  final int fileCount;
  final int dirCount;
  final int flags;

  _DirRow(Row row)
    : parentId = row['parent_id'] as int,
      id = row['id'] as int,
      name = row['name'] as String,
      size = row['size'] as int,
      fileCount = row['file_count'] as int,
      dirCount = row['dir_count'] as int,
      flags = row['flags'] as int;

  bool get isCollapsed => flags & ScanTree.flagCollapsed != 0;
  bool get isFollowedLink => flags & ScanTree.flagFollowedLink != 0;

  FileEntry toEntry(String? parentPath, int depth, {String? path}) => FileEntry(
    path: path ?? joinPath(parentPath!, name),
    isDirectory: true,
    size: size,
    depth: depth,
    parentPath: parentPath,
    isUnreadable: flags & ScanTree.flagUnreadable != 0,
    isCollapsed: isCollapsed,
    fileCount: fileCount,
    dirCount: dirCount,
  );
}
