import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import '../storage/file_list.dart';
import 'directory_lister.dart';
import 'scan_tree.dart';

/// A directory waiting to be listed.
class WalkTask {
  /// Row of this directory in the tree, or of the collapsed folder it is in.
  final int id;
  final String path;
  final int depth;

  /// Only the totals of this directory are wanted, not its entries.
  final bool isCollapsed;

  WalkTask(this.id, this.path, this.depth, {this.isCollapsed = false});
}

class WalkOptions {
  final Set<String> collapsedDirs;
  final int? maxDepth;
  final bool reportLinks;

  WalkOptions({
    required this.collapsedDirs,
    required this.maxDepth,
    required this.reportLinks,
  });
}

/// Two flags in native memory that every isolate can read without waiting
/// for a message to be delivered.
class WalkSignals {
  final Pointer<Int32> _memory;

  WalkSignals(this._memory);
  WalkSignals.fromAddress(int address) : _memory = Pointer.fromAddress(address);

  static const int byteCount = 8;

  int get address => _memory.address;

  bool get isCancelled => _memory[0] != 0;
  void cancel() => _memory[0] = 1;

  /// Workers that have run out of directories.
  int get idleWorkers => _memory[1];
  set idleWorkers(int count) => _memory[1] = count;
}

class WalkWorkerConfig {
  final int index;
  final SendPort coordinator;
  final int signalsAddress;
  final WalkOptions options;

  WalkWorkerConfig({
    required this.index,
    required this.coordinator,
    required this.signalsAddress,
    required this.options,
  });
}

sealed class WalkMessage {
  final int worker;
  WalkMessage(this.worker);
}

class WalkReady extends WalkMessage {
  final SendPort inbox;
  WalkReady(super.worker, this.inbox);
}

/// All directories the worker had are done.
class WalkIdle extends WalkMessage {
  WalkIdle(super.worker);
}

/// Directories handed back so that an idle worker can take them.
class WalkSurplus extends WalkMessage {
  final List<WalkTask> tasks;
  WalkSurplus(super.worker, this.tasks);
}

/// Findings since the previous batch.
///
/// Rows for new directories get their final number from the coordinator, so
/// workers use provisional ids: see [provisionalId].
class WalkBatch extends WalkMessage {
  static const _workerShift = 40;

  static int provisionalId(int worker, int sequence) =>
      (worker + 1) << _workerShift | sequence;
  static int workerOf(int id) => (id >> _workerShift) - 1;
  static int sequenceOf(int id) => id & ((1 << _workerShift) - 1);

  // Directories found, in the order of their provisional ids.
  final foundNames = <String>[];
  final foundParents = <int>[];
  final foundFlags = <int>[];

  // Directories listed.
  final listedIds = <int>[];
  final listedSizes = <int>[];
  final listedFiles = <int>[];
  final listedDirs = <int>[];
  final listedFlags = <int>[];
  final packedFiles = <Uint8List?>[];

  final shared = <SharedFiles>[];
  final unreadablePaths = <String>[];
  final links = <({int parent, String path, String name})>[];
  String lastPath = '';

  WalkBatch(super.worker);
}

/// Entry point of a walker isolate.
Future<void> walkWorkerMain(WalkWorkerConfig config) async {
  final inbox = ReceivePort();
  config.coordinator.send(WalkReady(config.index, inbox.sendPort));
  final walker = _Walker(config);
  try {
    await for (final tasks in inbox) {
      if (tasks == null) break;
      walker.walk(tasks as List<WalkTask>);
    }
  } finally {
    inbox.close();
    walker.dispose();
  }
}

class _Walker {
  static const _flushEvery = Duration(milliseconds: 50);
  static const _shareEvery = Duration(milliseconds: 1);

  final int _index;
  final SendPort _coordinator;
  final WalkSignals _signals;
  final WalkOptions _options;
  final _lister = DirectoryLister();
  final _stack = <WalkTask>[];
  final _sinceFlush = Stopwatch()..start();
  final _sinceShare = Stopwatch()..start();
  WalkBatch _batch;
  int _nextSequence = 0;

  // State of the directory being listed.
  late WalkTask _task;
  final _files = FileListBuilder();
  int _size = 0;
  int _fileCount = 0;
  int _dirCount = 0;
  final _sharedKeys = <int>[];
  final _sharedPositions = <int>[];

  _Walker(WalkWorkerConfig config)
    : _index = config.index,
      _coordinator = config.coordinator,
      _signals = WalkSignals.fromAddress(config.signalsAddress),
      _options = config.options,
      _batch = WalkBatch(config.index);

  void dispose() => _lister.dispose();

  void walk(List<WalkTask> tasks) {
    _stack.addAll(tasks);
    while (_stack.isNotEmpty && !_signals.isCancelled) {
      _listDirectory(_stack.removeLast());
      if (_sinceFlush.elapsed >= _flushEvery) _flush();
      if (_stack.length > 1 &&
          _signals.idleWorkers > 0 &&
          _sinceShare.elapsed >= _shareEvery) {
        _shareWork();
      }
    }
    _stack.clear();
    _flush();
    _coordinator.send(WalkIdle(_index));
  }

  /// Gives away the oldest half of the stack: those directories are closest
  /// to the root and most likely to have large trees below them.
  void _shareWork() {
    final count = _stack.length ~/ 2;
    final surplus = _stack.sublist(0, count);
    _stack.removeRange(0, count);
    // The coordinator has to know these directories before anyone reports
    // on their contents.
    _flush();
    _coordinator.send(WalkSurplus(_index, surplus));
    _sinceShare.reset();
  }

  void _flush() {
    _coordinator.send(_batch);
    _batch = WalkBatch(_index);
    _sinceFlush.reset();
  }

  void _listDirectory(WalkTask task) {
    _task = task;
    _files.clear();
    _size = 0;
    _fileCount = 0;
    _dirCount = 0;
    _sharedKeys.clear();
    _sharedPositions.clear();

    var flags = 0;
    if (!_lister.list(task.path, _onEntry)) {
      final exists =
          FileSystemEntity.typeSync(task.path, followLinks: false) !=
          FileSystemEntityType.notFound;
      if (exists) {
        flags = ScanTree.flagUnreadable;
        _batch.unreadablePaths.add(task.path);
      } else {
        // Deleted while it was being read: its files are gone as well.
        flags = ScanTree.flagVanished;
        _size = 0;
        _fileCount = 0;
        _sharedPositions.clear();
        _files.clear();
      }
    }

    if (_sharedPositions.isNotEmpty) {
      _batch.shared.add(
        SharedFiles(
          dir: task.id,
          path: task.path,
          files: task.isCollapsed ? null : _files.takeUnpacked(),
          keys: Int64List.fromList(_sharedKeys),
          positions: Int32List.fromList(_sharedPositions),
        ),
      );
    }
    _batch
      ..lastPath = task.path
      ..listedIds.add(task.id)
      ..listedSizes.add(_size)
      ..listedFiles.add(_fileCount)
      ..listedDirs.add(_dirCount)
      // A collapsed folder is not unreadable because something below it is.
      ..listedFlags.add(task.isCollapsed ? 0 : flags)
      // Lists with shared files are packed once it is known who owns them.
      ..packedFiles.add(
        task.isCollapsed || _sharedPositions.isNotEmpty
            ? null
            : _files.takePacked(),
      );
  }

  void _onEntry(RawEntry entry) {
    switch (entry.kind) {
      case EntryKind.file:
        if (entry.shareId == 0) {
          _size += entry.allocatedSize;
        } else {
          _sharedKeys
            ..add(entry.device)
            ..add(entry.shareId)
            ..add(entry.allocatedSize);
          _sharedPositions.add(_fileCount);
        }
        if (!_task.isCollapsed) {
          _files.add(
            entry.nameBytes,
            entry.nameStart,
            entry.nameLength,
            size: entry.allocatedSize,
          );
        }
        _fileCount++;
      case EntryKind.directory:
        if (!entry.isMountPoint) _onDirectory(entry);
      case EntryKind.self:
        _size += entry.allocatedSize;
      case EntryKind.link:
        _size += entry.allocatedSize;
        if (_options.reportLinks) {
          final name = entry.name;
          _batch.links.add((
            parent: _task.id,
            path: _join(_task.path, name),
            name: name,
          ));
        }
      case EntryKind.other:
        break;
    }
  }

  void _onDirectory(RawEntry entry) {
    final task = _task;
    final name = entry.name;
    final path = _join(task.path, name);

    if (task.isCollapsed) {
      _dirCount++;
      if (entry.isCloudOnly) return;
      _stack.add(WalkTask(task.id, path, task.depth + 1, isCollapsed: true));
      return;
    }

    final depth = task.depth + 1;
    final maxDepth = _options.maxDepth;
    final isCollapsed =
        _options.collapsedDirs.contains(name) ||
        maxDepth != null && depth > maxDepth;
    final id = WalkBatch.provisionalId(_index, _nextSequence++);
    _batch
      ..foundNames.add(name)
      ..foundParents.add(task.id)
      ..foundFlags.add(isCollapsed ? ScanTree.flagCollapsed : 0);
    if (entry.isCloudOnly) return;
    _stack.add(WalkTask(id, path, depth, isCollapsed: isCollapsed));
  }

  static String _join(String parent, String name) =>
      parent == '/' ? '/$name' : '$parent/$name';
}
