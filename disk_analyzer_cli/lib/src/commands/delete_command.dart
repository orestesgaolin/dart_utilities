import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;

import '../display/size_formatter.dart';
import '../scanner/directory_lister.dart';
import '../scanner/disk_scanner.dart';
import 'open_cache.dart';
import 'target_path.dart';

/// Deletes files or folders with confirmation.
class DeleteCommand extends Command<void> {
  @override
  final name = 'delete';

  @override
  final description = 'Delete a file or folder (with confirmation).';

  DeleteCommand() {
    argParser
      ..addFlag(
        'force',
        abbr: 'f',
        help: 'Skip confirmation prompt.',
        defaultsTo: false,
      )
      ..addFlag(
        'dry-run',
        abbr: 'n',
        help: 'Show what would be deleted without actually deleting.',
        defaultsTo: false,
      );
  }

  @override
  Future<void> run() async {
    final rest = argResults!.rest;
    if (rest.isEmpty) {
      stderr.writeln('Error: Please specify a path to delete.');
      stderr.writeln('Usage: disk_analyzer_cli delete <path>');
      return;
    }

    // A symbolic link is deleted itself, so only resolve the way to it.
    final path = p.canonicalize(rest.first);
    final targetPath = p.join(
      resolveTargetPath(p.dirname(path)),
      p.basename(path),
    );
    final force = argResults!.flag('force');
    final dryRun = argResults!.flag('dry-run');

    final type = FileSystemEntity.typeSync(targetPath, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      stderr.writeln('Error: Path does not exist: $targetPath');
      return;
    }

    final entityType = switch (type) {
      FileSystemEntityType.directory => 'directory',
      FileSystemEntityType.link => 'symbolic link',
      _ => 'file',
    };
    final size = await _allocatedSize(targetPath, type);

    stdout.writeln('');
    stdout.writeln('  🗑️  Delete $entityType: $targetPath');
    stdout.writeln('  Size: ${SizeFormatter.format(size)}');
    stdout.writeln('');

    if (dryRun) {
      stdout.writeln('  [DRY RUN] Would delete $entityType ($targetPath)');
      return;
    }

    if (!force) {
      stdout.write('  Are you sure? (y/N) ');
      final answer = stdin.readLineSync()?.trim().toLowerCase();
      if (answer != 'y' && answer != 'yes') {
        stdout.writeln('  Cancelled.');
        return;
      }
    }

    try {
      switch (type) {
        case FileSystemEntityType.directory:
          Directory(targetPath).deleteSync(recursive: true);
        case FileSystemEntityType.link:
          Link(targetPath).deleteSync();
        default:
          File(targetPath).deleteSync();
      }
      stdout.writeln('  ✅ Deleted: $targetPath');
      stdout.writeln('  💾 Freed: ${SizeFormatter.format(size)}');

      final db = openCache();
      try {
        final scan = db.findScanContaining(targetPath);
        if (scan == null) return;
        if (scan.rootPath == targetPath) {
          db.deleteScan(scan.id);
        } else if (db.getEntry(scan.id, targetPath) != null) {
          db.refreshDirectory(scan.id, p.dirname(targetPath));
          stdout.writeln('  ℹ️  Updated the cached scan of ${scan.rootPath}.');
        }
      } finally {
        db.close();
      }
    } catch (e) {
      stderr.writeln('  ❌ Failed to delete: $e');
    }
  }

  /// Bytes on disk, which is what deleting frees at most.
  Future<int> _allocatedSize(String path, FileSystemEntityType type) async {
    if (type == FileSystemEntityType.directory) {
      final tree = await DiskScanner(maxDepth: 0).scan(path);
      tree.finish();
      return tree.totalSize;
    }
    var size = 0;
    final name = p.basename(path);
    final lister = DirectoryLister();
    lister.list(p.dirname(path), (entry) {
      if (entry.kind == EntryKind.file && entry.name == name) {
        size = entry.allocatedSize;
      }
    });
    lister.dispose();
    return size;
  }
}
