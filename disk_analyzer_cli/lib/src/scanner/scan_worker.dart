import 'dart:isolate';

import 'package:path/path.dart' as p;

import '../storage/database.dart';
import 'cached_scan.dart';
import 'disk_scanner.dart';

/// Configuration sent to the scan worker isolate.
class ScanWorkerConfig {
  final SendPort sendPort;
  final String dbPath;
  final String targetPath;
  final int scanId;
  final List<String> collapsedDirs;

  ScanWorkerConfig({
    required this.sendPort,
    required this.dbPath,
    required this.targetPath,
    required this.scanId,
    this.collapsedDirs = const [],
  });
}

/// Messages sent from the worker to the main isolate.
sealed class ScanWorkerMessage {}

class ScanWorkerProgress extends ScanWorkerMessage {
  final int filesScanned;
  final int bytesScanned;
  ScanWorkerProgress({required this.filesScanned, required this.bytesScanned});
}

class ScanWorkerDone extends ScanWorkerMessage {
  final int totalSize;
  final int fileCount;
  ScanWorkerDone({required this.totalSize, required this.fileCount});
}

class ScanWorkerError extends ScanWorkerMessage {
  final String message;
  ScanWorkerError(this.message);
}

/// Entry point for the scan worker isolate.
///
/// Opens its own DB connection, so that reading in the main isolate goes on
/// while the result is written.
@pragma('vm:entry-point')
Future<void> scanWorkerEntry(ScanWorkerConfig config) async {
  final sendPort = config.sendPort;

  DiskDatabase? db;
  try {
    db = DiskDatabase.open(config.dbPath);
    final result = await scanIntoCache(
      db,
      config.targetPath,
      DiskScanner(collapsedDirs: config.collapsedDirs),
      scanId: config.scanId,
      onProgress: (progress) {
        sendPort.send(
          ScanWorkerProgress(
            filesScanned: progress.filesScanned,
            bytesScanned: progress.bytesScanned,
          ),
        );
      },
    );
    sendPort.send(
      ScanWorkerDone(
        totalSize: result.tree.totalSize,
        fileCount: result.tree.fileCount,
      ),
    );
  } catch (e) {
    sendPort.send(ScanWorkerError(e.toString()));
  } finally {
    db?.close();
  }
}

/// Launches a scan in a background isolate.
///
/// Returns a [ScanWorkerHandle] that can be used to listen for progress
/// and completion.
Future<ScanWorkerHandle> launchScanWorker({
  required String dbPath,
  required String targetPath,
  required int scanId,
  List<String> collapsedDirs = const [],
}) async {
  final receivePort = ReceivePort();
  final errorPort = ReceivePort();
  final exitPort = ReceivePort();

  final config = ScanWorkerConfig(
    sendPort: receivePort.sendPort,
    dbPath: dbPath,
    targetPath: targetPath,
    scanId: scanId,
    collapsedDirs: collapsedDirs,
  );

  await Isolate.spawn(
    scanWorkerEntry,
    config,
    onError: errorPort.sendPort,
    onExit: exitPort.sendPort,
    debugName: 'scan-worker:${p.basename(targetPath)}',
  );

  return ScanWorkerHandle._(receivePort, errorPort, exitPort);
}

/// Handle to a running scan worker, providing a stream of messages.
class ScanWorkerHandle {
  final ReceivePort _receivePort;
  final ReceivePort _errorPort;
  final ReceivePort _exitPort;

  ScanWorkerHandle._(this._receivePort, this._errorPort, this._exitPort);

  /// Listen for worker messages. Calls [onProgress], [onDone], or [onError].
  /// Automatically cleans up ports when the worker exits.
  void listen({
    required void Function(ScanWorkerProgress) onProgress,
    required void Function(ScanWorkerDone) onDone,
    required void Function(String error) onError,
  }) {
    var completed = false;

    _receivePort.listen((message) {
      if (message is ScanWorkerProgress) {
        onProgress(message);
      } else if (message is ScanWorkerDone) {
        completed = true;
        onDone(message);
      } else if (message is ScanWorkerError) {
        completed = true;
        onError(message.message);
      }
    });

    _errorPort.listen((message) {
      if (!completed) {
        final errorMsg = message is List ? message.join(': ') : '$message';
        onError('Isolate error: $errorMsg');
        completed = true;
      }
    });

    _exitPort.listen((_) {
      if (!completed) {
        onError('Worker exited unexpectedly');
      }
      _dispose();
    });
  }

  void _dispose() {
    _receivePort.close();
    _errorPort.close();
    _exitPort.close();
  }
}
