import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;

import '../config.dart';
import '../display/scan_notes.dart';
import '../display/size_formatter.dart';
import '../scanner/cached_scan.dart';
import '../scanner/disk_scanner.dart';
import 'open_cache.dart';

/// Scans a directory and caches the results in SQLite.
class ScanCommand extends Command<void> {
  @override
  final name = 'scan';

  @override
  final description = 'Scan a directory and cache disk usage data.';

  ScanCommand() {
    argParser
      ..addFlag(
        'follow-links',
        help: 'Follow symbolic links that lead out of the scanned directory.',
        defaultsTo: false,
      )
      ..addOption(
        'max-depth',
        help:
            'Store details only down to this depth. Deeper folders still '
            'count towards the sizes.',
        valueHelp: 'N',
      )
      ..addOption(
        'timeout',
        help: 'Stop scanning after this duration (e.g., 5m, 1h, 30s).',
        valueHelp: 'DURATION',
      )
      ..addMultiOption(
        'ignore-dirs',
        help:
            'Directory names to collapse (record size only, don\'t store '
            'their content). Defaults to config file values '
            '(node_modules, .git).',
        valueHelp: 'NAME',
      )
      ..addOption(
        'jobs',
        abbr: 'j',
        help: 'Number of directories to read in parallel.',
        defaultsTo: '${DiskScanner.defaultWorkers}',
        valueHelp: 'N',
      );
  }

  @override
  Future<void> run() async {
    final rest = argResults!.rest;
    final targetPath = rest.isEmpty ? Directory.current.path : rest.first;
    final absPath = p.canonicalize(targetPath);

    if (!Directory(absPath).existsSync()) {
      stderr.writeln('Error: Directory does not exist: $absPath');
      return;
    }

    final maxDepthStr = argResults!.option('max-depth');
    final maxDepth = maxDepthStr != null ? int.tryParse(maxDepthStr) : null;
    final timeoutStr = argResults!.option('timeout');
    final timeout = timeoutStr != null ? _parseDuration(timeoutStr) : null;
    final ignoreDirsArg = argResults!.multiOption('ignore-dirs');
    final jobs = int.tryParse(argResults!.option('jobs')!);

    if (timeoutStr != null && timeout == null) {
      stderr.writeln('Error: Invalid timeout format. Use e.g., 30s, 5m, 1h.');
      return;
    }
    if (jobs == null || jobs <= 0) {
      stderr.writeln('Error: --jobs must be a positive integer.');
      return;
    }

    final scanner = DiskScanner(
      followLinks: argResults!.flag('follow-links'),
      maxDepth: maxDepth,
      timeout: timeout,
      workers: jobs,
      // CLI override or fall back to config file
      collapsedDirs: ignoreDirsArg.isNotEmpty
          ? ignoreDirsArg
          : AnalyzerConfig.load().collapsedDirs,
    );

    final db = openCache();

    var isInterrupted = false;
    final interrupts = ProcessSignal.sigint.watch().listen((_) {
      // The first Ctrl+C saves what was found so far, the second one quits.
      if (isInterrupted) exit(130);
      isInterrupted = true;
      scanner.cancel();
    });

    final timeoutInfo = timeout != null ? ' (timeout: $timeoutStr)' : '';
    stdout.writeln('  🔍 Scanning $absPath ...$timeoutInfo');
    final stopwatch = Stopwatch()..start();

    try {
      final result = await scanIntoCache(
        db,
        absPath,
        scanner,
        onMerge: (parent, scannedPath) {
          stdout.writeln(
            '  📎 Merging into parent scan #${parent.id} (${parent.rootPath})',
          );
          if (p.basename(scannedPath) != p.basename(absPath)) {
            stdout.writeln(
              '  📎 The parent scan has no details of $scannedPath yet, '
              'so all of it is scanned',
            );
          }
        },
        onProgress: stdout.hasTerminal
            ? (progress) => _printProgress(progress, stopwatch.elapsed)
            : null,
      );
      stopwatch.stop();
      _printSummary(result, stopwatch.elapsed);
      if (isInterrupted) exitCode = 130;
    } finally {
      await interrupts.cancel();
      db.close();
    }
  }

  void _printProgress(ScanProgress progress, Duration elapsed) {
    final line =
        '  🔍 Scanning [${_formatElapsed(elapsed)}] '
        '${progress.filesScanned} files, '
        '${progress.dirsScanned} dirs, '
        '${SizeFormatter.format(progress.bytesScanned)} '
        '· ../${p.basename(progress.currentPath)}';
    // A line that wraps could not be overwritten by the next one.
    final width = stdout.terminalColumns - 2;
    final visible = line.length > width ? line.substring(0, width) : line;
    stdout.write('\r$visible\x1b[K');
  }

  void _printSummary(CachedScan result, Duration elapsed) {
    final tree = result.tree;
    if (stdout.hasTerminal) stdout.write('\r\x1b[K');
    if (tree.isPartial) {
      stdout
        ..writeln('  ⏱️  Scan stopped after ${_formatElapsed(elapsed)}')
        ..writeln('  Partial results have been saved.');
    } else {
      stdout.writeln('  ✅ Scan complete!');
    }

    stdout
      ..writeln('')
      ..writeln('  📊 Summary')
      ..writeln('  ${'─' * 40}')
      ..writeln('  Path:        ${result.scannedPath}')
      ..writeln('  Total size:  ${SizeFormatter.format(tree.totalSize)}')
      ..writeln('  Files:       ${tree.fileCount}')
      ..writeln('  Directories: ${tree.dirCount}')
      ..writeln('  Time:        ${_formatElapsed(elapsed)}')
      ..writeln('  Scan ID:     ${result.scan.id}')
      ..writeln('  Status:      ${tree.isPartial ? 'interrupted' : 'complete'}');
    if (result.isMerged) {
      stdout.writeln('  Merged into: ${result.scan.rootPath}');
    } else {
      for (final note in ScanNotes.describe(result.scan)) {
        stdout.writeln('  $note');
      }
    }
    for (final path in tree.unreadableSamples) {
      stderr.writeln('    ⚠️  Cannot read $path');
    }
    final more = tree.unreadableDirs - tree.unreadableSamples.length;
    if (more > 0) stderr.writeln('    ... and $more more');
    stdout.writeln('');
  }

  Duration? _parseDuration(String input) {
    final regex = RegExp(r'^(\d+)\s*(s|m|h)$', caseSensitive: false);
    final match = regex.firstMatch(input.trim());
    if (match == null) return null;
    final value = int.parse(match.group(1)!);
    return switch (match.group(2)!.toLowerCase()) {
      's' => Duration(seconds: value),
      'm' => Duration(minutes: value),
      'h' => Duration(hours: value),
      _ => null,
    };
  }

  String _formatElapsed(Duration d) {
    if (d.inHours > 0) {
      return '${d.inHours}h ${d.inMinutes.remainder(60)}m ${d.inSeconds.remainder(60)}s';
    } else if (d.inMinutes > 0) {
      return '${d.inMinutes}m ${d.inSeconds.remainder(60)}s';
    } else if (d.inSeconds > 0) {
      return '${d.inSeconds}.${(d.inMilliseconds.remainder(1000) ~/ 100)}s';
    }
    return '${d.inMilliseconds}ms';
  }
}
