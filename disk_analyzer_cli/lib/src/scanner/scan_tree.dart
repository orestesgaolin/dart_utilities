import 'dart:typed_data';

import '../storage/file_list.dart';

/// Identifies file data that several directory entries may point at.
typedef ShareKey = ({int device, int id});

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
  final _flags = IntColumn();
  final _shared = <SharedFiles>[];

  /// The directory that is charged for data that may have several names.
  final shareOwners = <ShareKey, int>{};

  /// Files that were found but not counted again, and what they would have
  /// added to the total.
  int duplicateFiles = 0;
  int duplicateBytes = 0;

  int unreadableDirs = 0;
  final unreadableSamples = <String>[];

  /// True when the scan was stopped before it saw everything.
  bool isPartial = false;

  bool _isFinished = false;

  ScanTree(this.rootPath) {
    addDirectory(parent: -1, name: rootPath);
  }

  int get length => names.length;
  int parentOf(int dir) => _parents[dir];
  int sizeOf(int dir) => _sizes[dir];
  int fileCountOf(int dir) => _fileCounts[dir];
  int dirCountOf(int dir) => _dirCounts[dir];
  int flagsOf(int dir) => _flags[dir];

  int get totalSize => _sizes[0];
  int get fileCount => _fileCounts[0];
  int get dirCount => _dirCounts[0];

  int addDirectory({required int parent, required String name, int flags = 0}) {
    names.add(name);
    packedFiles.add(null);
    _parents.add(parent);
    _sizes.add(0);
    _fileCounts.add(0);
    _dirCounts.add(0);
    _flags.add(flags);
    return names.length - 1;
  }

  void addUsage(
    int dir, {
    required int size,
    required int files,
    required int dirs,
  }) {
    _sizes[dir] += size;
    _fileCounts[dir] += files;
    _dirCounts[dir] += dirs;
  }

  void addFlags(int dir, int flags) => _flags[dir] |= flags;

  void addShared(SharedFiles files) => _shared.add(files);

  /// Settles which directory pays for shared data, then rolls sizes up.
  ///
  /// The first path in alphabetical order is charged, so that repeated scans
  /// agree although directories are visited in a different order every time.
  /// [isOwnedElsewhere] reports data that is already charged to a directory
  /// outside of this tree.
  void finish({bool Function(ShareKey key)? isOwnedElsewhere}) {
    if (_isFinished) throw StateError('The sizes are rolled up already');
    _isFinished = true;
    for (var dir = 1; dir < length; dir++) {
      _flags[dir] |= _flags[_parents[dir]] & flagVanished;
    }
    _settleShared(isOwnedElsewhere ?? (_) => false);
    for (var dir = length - 1; dir > 0; dir--) {
      if (_flags[dir] & flagVanished != 0) continue;
      final parent = _parents[dir];
      _sizes[parent] += _sizes[dir];
      _fileCounts[parent] += _fileCounts[dir];
      _dirCounts[parent] += _dirCounts[dir] + 1;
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
          _sizes[shared.dir] += shared.sizeAt(i);
          continue;
        }
        duplicates.add(shared.positions[i]);
        duplicateFiles++;
        duplicateBytes += shared.sizeAt(i);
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
