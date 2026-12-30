import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:ffi/ffi.dart';

import 'scan_tree.dart';
import 'walk_worker.dart';

/// Progress data reported during a scan.
class ScanProgress {
  final String currentPath;
  final int filesScanned;
  final int dirsScanned;

  /// Bytes seen so far. Files that share their data are only added at the
  /// end, when it is known which of them were seen before.
  final int bytesScanned;

  ScanProgress({
    required this.currentPath,
    required this.filesScanned,
    required this.dirsScanned,
    required this.bytesScanned,
  });
}

typedef ScanProgressCallback = void Function(ScanProgress progress);

/// Scans a directory tree with several isolates and computes disk usage.
///
/// Sizes are allocated bytes, as in `du`. Data that is reachable through more
/// than one name (hard links, APFS clones) is counted once, symbolic links
/// are not followed unless [followLinks] is set, and other file systems
/// mounted below the scanned directory are left out.
class DiskScanner {
  /// Follow symbolic links to directories outside of the scanned directory.
  /// Links to something inside of it are skipped: that is counted already.
  final bool followLinks;

  /// Directories nested deeper than this are counted but not stored.
  final int? maxDepth;

  final Duration? timeout;

  /// Names of directories that are counted but not stored in detail.
  final Set<String> collapsedDirs;

  final int workers;

  WalkSignals? _signals;
  bool _isCancelled = false;

  DiskScanner({
    this.followLinks = false,
    this.maxDepth,
    this.timeout,
    Iterable<String> collapsedDirs = const [],
    int? workers,
  }) : collapsedDirs = collapsedDirs.toSet(),
       workers = workers ?? defaultWorkers;

  /// The kernel serializes parts of the lookup, so more isolates than this
  /// mostly wait for each other.
  static int get defaultWorkers => Platform.numberOfProcessors.clamp(1, 6);

  /// Stops a running scan. [scan] then completes with a partial result.
  void cancel() {
    _isCancelled = true;
    _signals?.cancel();
  }

  /// Scans [rootPath].
  ///
  /// The result still has to be completed with [ScanTree.finish].
  Future<ScanTree> scan(
    String rootPath, {
    ScanProgressCallback? onProgress,
  }) async {
    final root = Directory(rootPath);
    if (!root.existsSync()) {
      throw ArgumentError('Directory does not exist: $rootPath');
    }
    final resolvedRoot = root.resolveSymbolicLinksSync();

    final memory = calloc<Int8>(WalkSignals.byteCount);
    final signals = _signals = WalkSignals(memory.cast());
    if (_isCancelled) signals.cancel();
    final timer = timeout == null ? null : Timer(timeout!, cancel);
    try {
      return await _Coordinator(
        tree: ScanTree(resolvedRoot),
        signals: signals,
        workerCount: math.max(1, workers),
        options: WalkOptions(
          collapsedDirs: collapsedDirs,
          maxDepth: maxDepth,
          reportLinks: followLinks,
        ),
        onProgress: onProgress,
      ).run();
    } finally {
      timer?.cancel();
      _signals = null;
      calloc.free(memory);
    }
  }
}

/// Hands out directories to the walker isolates and assembles their findings.
class _Coordinator {
  static const _progressEvery = Duration(milliseconds: 100);

  final ScanTree tree;
  final WalkSignals signals;
  final int workerCount;
  final WalkOptions options;
  final ScanProgressCallback? onProgress;

  final _inbox = ReceivePort();
  final _errors = ReceivePort();
  final _exits = ReceivePort();
  final _workers = <int, SendPort>{};
  final _idle = <int>{};
  final _queue = <WalkTask>[];

  /// Row of every directory by worker and sequence number.
  late final _rows = List.generate(workerCount, (_) => IntColumn());

  final _followedTargets = <String>{};
  final _sinceProgress = Stopwatch()..start();
  int _files = 0;
  int _dirs = 0;
  int _bytes = 0;

  _Coordinator({
    required this.tree,
    required this.signals,
    required this.workerCount,
    required this.options,
    required this.onProgress,
  });

  Future<ScanTree> run() async {
    final done = Completer<void>();
    final allExited = Completer<void>();
    var spawned = 0;
    var exited = 0;
    var isClosing = false;

    _errors.listen((error) {
      if (done.isCompleted) return;
      final details = error as List<Object?>;
      done.completeError(
        StateError('Scan worker failed: ${details[0]}'),
        StackTrace.fromString('${details[1]}'),
      );
    });
    _exits.listen((_) {
      exited++;
      if (isClosing && exited == spawned) allExited.complete();
    });
    _inbox.listen((message) {
      if (done.isCompleted) {
        // Small trees are done before the last isolates have started.
        if (message is WalkReady) message.inbox.send(null);
        return;
      }
      try {
        if (_handle(message as WalkMessage)) done.complete();
      } catch (error, stackTrace) {
        done.completeError(error, stackTrace);
      }
    });

    _queue.add(WalkTask(0, tree.rootPath, 0));
    try {
      for (var i = 0; i < workerCount && !done.isCompleted; i++) {
        await Isolate.spawn(
          walkWorkerMain,
          WalkWorkerConfig(
            index: i,
            coordinator: _inbox.sendPort,
            signalsAddress: signals.address,
            options: options,
          ),
          onError: _errors.sendPort,
          onExit: _exits.sendPort,
          debugName: 'disk-walker-$i',
        );
        spawned++;
      }
      await done.future;
      if (tree.flagsOf(0) & ScanTree.flagVanished != 0) {
        throw FileSystemException('Deleted during the scan', tree.rootPath);
      }
      tree.isPartial = signals.isCancelled;
      return tree;
    } finally {
      // The signals are freed by the caller, so nobody may read them anymore.
      signals.cancel();
      for (final worker in _workers.values) {
        worker.send(null);
      }
      isClosing = true;
      if (exited < spawned) await allExited.future;
      _inbox.close();
      _errors.close();
      _exits.close();
    }
  }

  /// Returns true once nobody is working and nothing is left to hand out.
  bool _handle(WalkMessage message) {
    switch (message) {
      case WalkReady():
        _workers[message.worker] = message.inbox;
        _idle.add(message.worker);
      case WalkIdle():
        _idle.add(message.worker);
      case WalkSurplus():
        _queue.addAll(message.tasks);
      case WalkBatch():
        _addBatch(message);
    }
    if (signals.isCancelled) _queue.clear();
    _handOut();
    return _queue.isEmpty && _idle.length == _workers.length;
  }

  void _handOut() {
    while (_queue.isNotEmpty && _idle.isNotEmpty) {
      final worker = _idle.first;
      _idle.remove(worker);
      final count = (_queue.length / (_idle.length + 1)).ceil();
      final tasks = _queue.sublist(_queue.length - count);
      _queue.length -= count;
      _workers[worker]!.send(tasks);
    }
    signals.idleWorkers = _idle.length;
  }

  int _rowOf(int id) {
    final worker = WalkBatch.workerOf(id);
    // Rows created by the coordinator itself: the root and followed links.
    if (worker < 0) return id;
    return _rows[worker][WalkBatch.sequenceOf(id)];
  }

  void _addBatch(WalkBatch batch) {
    final rows = _rows[batch.worker];
    for (var i = 0; i < batch.foundNames.length; i++) {
      rows.add(
        tree.addDirectory(
          parent: _rowOf(batch.foundParents[i]),
          name: batch.foundNames[i],
          flags: batch.foundFlags[i],
        ),
      );
    }
    for (var i = 0; i < batch.listedIds.length; i++) {
      final row = _rowOf(batch.listedIds[i]);
      tree
        ..addUsage(
          row,
          size: batch.listedSizes[i],
          files: batch.listedFiles[i],
          dirs: batch.listedDirs[i],
        )
        ..addFlags(row, batch.listedFlags[i]);
      final packed = batch.packedFiles[i];
      if (packed != null) tree.packedFiles[row] = packed;
      _files += batch.listedFiles[i];
      _bytes += batch.listedSizes[i];
    }
    _dirs += batch.listedIds.length;
    for (final shared in batch.shared) {
      tree.addShared(
        SharedFiles(
          dir: _rowOf(shared.dir),
          path: shared.path,
          files: shared.files,
          keys: shared.keys,
          positions: shared.positions,
        ),
      );
    }
    tree.unreadableDirs += batch.unreadablePaths.length;
    if (tree.unreadableSamples.length < 5) {
      tree.unreadableSamples.addAll(
        batch.unreadablePaths.take(5 - tree.unreadableSamples.length),
      );
    }
    for (final link in batch.links) {
      _follow(_rowOf(link.parent), link.path, link.name);
    }

    if (onProgress != null && _sinceProgress.elapsed >= _progressEvery) {
      _sinceProgress.reset();
      onProgress!(
        ScanProgress(
          currentPath: batch.lastPath,
          filesScanned: _files,
          dirsScanned: _dirs,
          bytesScanned: _bytes,
        ),
      );
    }
  }

  /// Queues the directory that a symbolic link points at, unless its content
  /// is or will be counted under another path.
  void _follow(int parent, String path, String name) {
    final String target;
    try {
      if (!FileSystemEntity.isDirectorySync(path)) return;
      target = Link(path).resolveSymbolicLinksSync();
    } on FileSystemException {
      return; // A dangling link or a cycle.
    }
    bool overlaps(String a, String b) => isWithin(a, b) || isWithin(b, a);
    if (overlaps(tree.rootPath, target) ||
        _followedTargets.any((followed) => overlaps(followed, target))) {
      return;
    }
    _followedTargets.add(target);
    final row = tree.addDirectory(parent: parent, name: name);
    _queue.add(WalkTask(row, target, 1));
  }
}

/// Whether [path] is [directory] itself or something below it.
bool isWithin(String directory, String path) =>
    path == directory ||
    path.startsWith(directory.endsWith('/') ? directory : '$directory/');
