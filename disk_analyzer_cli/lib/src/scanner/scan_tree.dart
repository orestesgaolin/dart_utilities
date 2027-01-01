import 'dart:typed_data';

import '../storage/file_list.dart';

/// Identifies file data that several directory entries may point at.
typedef ShareKey = ({int device, int id});

/// What a directory adds up to, including everything below it.
class Usage {
  final int size;
  final int files;
  final int dirs;

  /// Files that were found but not counted again, and what they would have
  /// added to [size].
  final int duplicateFiles;
  final int duplicateBytes;

  final int unreadableDirs;

  const Usage({
    this.size = 0,
    this.files = 0,
    this.dirs = 0,
    this.duplicateFiles = 0,
    this.duplicateBytes = 0,
    this.unreadableDirs = 0,
  });

  /// In the order of the constructor's parameters.
  List<int> get values => [
    size,
    files,
    dirs,
    duplicateFiles,
    duplicateBytes,
    unreadableDirs,
  ];

  bool get isZero => values.every((value) => value == 0);

  Usage operator +(Usage other) => Usage(
    size: size + other.size,
    files: files + other.files,
    dirs: dirs + other.dirs,
    duplicateFiles: duplicateFiles + other.duplicateFiles,
    duplicateBytes: duplicateBytes + other.duplicateBytes,
    unreadableDirs: unreadableDirs + other.unreadableDirs,
  );

  Usage operator -(Usage other) => Usage(
    size: size - other.size,
    files: files - other.files,
    dirs: dirs - other.dirs,
    duplicateFiles: duplicateFiles - other.duplicateFiles,
    duplicateBytes: duplicateBytes - other.duplicateBytes,
    unreadableDirs: unreadableDirs - other.unreadableDirs,
  );
}

/// The files of one directory whose data is shared with other files.
class SharedFiles {
  int dir;
  final String path;

  /// The complete, unpacked file list of the directory. Null for folders
  /// whose files are only counted, not stored.
  final Uint8List? files;

  /// Triples of device, share id and allocated size.
  final Int64List keys;

  /// For every triple in [keys], the position of the file within [files].
  final Int32List positions;

  SharedFiles({
    required this.dir,
    required this.path,
    required this.files,
    required this.keys,
    required this.positions,
  });

  int get length => positions.length;
  ShareKey keyAt(int i) => (device: keys[i * 3], id: keys[i * 3 + 1]);
  int sizeAt(int i) => keys[i * 3 + 2];
}

/// Result of a scan: one row per directory, with its files already packed.
///
/// Row 0 is the scanned directory, and parents always precede their children.
class ScanTree {
  static const flagUnreadable = 1;
  static const flagCollapsed = 2;

  /// Deleted between being listed by its parent and being opened.
  static const flagVanished = 4;

  /// Reached through a symbolic link that was followed.
  static const flagFollowedLink = 8;

  final String rootPath;

  final names = <String>[];
  final packedFiles = <Uint8List?>[];
  final _parents = IntColumn();
  final _sizes = IntColumn();
  final _fileCounts = IntColumn();
  final _dirCounts = IntColumn();
  final _duplicateFiles = IntColumn();
  final _duplicateBytes = IntColumn();
  final _unreadableDirs = IntColumn();
  final _flags = IntColumn();
  final _shared = <SharedFiles>[];

  /// The directory that is charged for data that may have several names.
  final shareOwners = <ShareKey, int>{};

  final unreadableSamples = <String>[];

  /// True when the scan was stopped before it saw everything.
  bool isPartial = false;

  bool _isFinished = false;

  ScanTree(this.rootPath) {
    addDirectory(parent: -1, name: rootPath);
  }

  int get length => names.length;
  int parentOf(int dir) => _parents[dir];
  int flagsOf(int dir) => _flags[dir];
  Usage usageOf(int dir) => Usage(
    size: _sizes[dir],
    files: _fileCounts[dir],
    dirs: _dirCounts[dir],
    duplicateFiles: _duplicateFiles[dir],
    duplicateBytes: _duplicateBytes[dir],
    unreadableDirs: _unreadableDirs[dir],
  );

  int get totalSize => _sizes[0];
  int get fileCount => _fileCounts[0];
  int get dirCount => _dirCounts[0];
  int get unreadableDirs => _unreadableDirs[0];

  int addDirectory({required int parent, required String name, int flags = 0}) {
    names.add(name);
    packedFiles.add(null);
    _parents.add(parent);
    _sizes.add(0);
    _fileCounts.add(0);
    _dirCounts.add(0);
    _duplicateFiles.add(0);
    _duplicateBytes.add(0);
    _unreadableDirs.add(0);
    _flags.add(flags);
    return names.length - 1;
  }

  void addUsage(int dir, Usage usage) {
    _sizes[dir] += usage.size;
    _fileCounts[dir] += usage.files;
    _dirCounts[dir] += usage.dirs;
    _duplicateFiles[dir] += usage.duplicateFiles;
    _duplicateBytes[dir] += usage.duplicateBytes;
    _unreadableDirs[dir] += usage.unreadableDirs;
  }

  void addFlags(int dir, int flags) => _flags[dir] |= flags;

  void addShared(SharedFiles files) => _shared.add(files);

  /// Settles which directory pays for shared data, then rolls usage up.
  ///
  /// The first path in alphabetical order is charged, so that repeated scans
  /// agree although directories are visited in a different order every time.
  /// [isOwnedElsewhere] reports data that is already charged to a directory
  /// outside of this tree.
  void finish({bool Function(ShareKey key)? isOwnedElsewhere}) {
    if (_isFinished) throw StateError('The usage is rolled up already');
    _isFinished = true;
    for (var dir = 1; dir < length; dir++) {
      _flags[dir] |= _flags[_parents[dir]] & flagVanished;
    }
    _settleShared(isOwnedElsewhere ?? (_) => false);
    for (var dir = length - 1; dir > 0; dir--) {
      if (_flags[dir] & flagVanished != 0) continue;
      addUsage(_parents[dir], usageOf(dir) + const Usage(dirs: 1));
    }
  }

  void _settleShared(bool Function(ShareKey key) isOwnedElsewhere) {
    _shared.sort((a, b) => a.path.compareTo(b.path));
    final builder = FileListBuilder();
    for (final shared in _shared) {
      if (_flags[shared.dir] & flagVanished != 0) continue;
      final duplicates = <int>{};
      for (var i = 0; i < shared.length; i++) {
        final key = shared.keyAt(i);
        if (!shareOwners.containsKey(key) && !isOwnedElsewhere(key)) {
          shareOwners[key] = shared.dir;
          addUsage(shared.dir, Usage(size: shared.sizeAt(i)));
          continue;
        }
        duplicates.add(shared.positions[i]);
        addUsage(
          shared.dir,
          Usage(duplicateFiles: 1, duplicateBytes: shared.sizeAt(i)),
        );
      }

      final files = shared.files;
      if (files == null) continue;
      builder.clear();
      FileListBuilder.visit(files, (index, start, length, size, _) {
        final isDuplicate = duplicates.contains(index);
        builder.add(
          files,
          start,
          length,
          size: isDuplicate ? 0 : size,
          isDuplicate: isDuplicate,
        );
      });
      packedFiles[shared.dir] = builder.takePacked();
    }
    _shared.clear();
  }

  /// Directory rows ordered by parent, which is the order of the primary key.
  Iterable<int> get rowsByParent sync* {
    final start = Int32List(length + 2);
    for (var dir = 0; dir < length; dir++) {
      start[_parents[dir] + 2]++;
    }
    for (var i = 1; i < start.length; i++) {
      start[i] += start[i - 1];
    }
    final order = Int32List(length);
    for (var dir = 0; dir < length; dir++) {
      order[start[_parents[dir] + 1]++] = dir;
    }
    for (final dir in order) {
      if (_flags[dir] & flagVanished == 0) yield dir;
    }
  }
}

/// A growable list of unboxed integers.
class IntColumn {
  Int64List _values = Int64List(1024);
  int length = 0;

  int operator [](int index) => _values[index];
  void operator []=(int index, int value) => _values[index] = value;

  void add(int value) {
    if (length == _values.length) {
      _values = Int64List(length * 2)..setRange(0, length, _values);
    }
    _values[length++] = value;
  }
}
