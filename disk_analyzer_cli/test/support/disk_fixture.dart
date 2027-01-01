import 'dart:io';

import 'package:disk_analyzer_cli/disk_analyzer_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// A real directory tree with a cache database next to it.
class DiskFixture {
  final Directory _temp;

  /// Root of the tree, free of symbolic links.
  final String root;
  final String dbPath;
  late DiskDatabase db;

  DiskFixture._(this._temp, this.root, this.dbPath) {
    db = DiskDatabase.open(dbPath);
  }

  factory DiskFixture() {
    final temp = Directory.systemTemp.createTempSync('disk_analyzer_test');
    final base = temp.resolveSymbolicLinksSync();
    Directory(p.join(base, 'tree')).createSync();
    return DiskFixture._(temp, p.join(base, 'tree'), p.join(base, 'cache.db'));
  }

  void dispose() {
    db.close();
    Process.runSync('chmod', ['-R', 'u+rwx', root]);
    _temp.deleteSync(recursive: true);
  }

  String path(String relative) => p.join(root, relative);

  void write(String relative, int bytes) {
    File(path(relative))
      ..parent.createSync(recursive: true)
      ..writeAsBytesSync(List.filled(bytes, 7), flush: true);
  }

  void hardLink(String existing, String link) =>
      run('ln', [path(existing), path(link)]);

  void symlink(String target, String link) =>
      Link(path(link)).createSync(target);

  void run(String executable, List<String> arguments) {
    final result = Process.runSync(
      executable,
      arguments,
      workingDirectory: root,
    );
    if (result.exitCode != 0) {
      throw StateError('$executable $arguments: ${result.stderr}');
    }
  }

  Future<CachedScan> scan({
    String relative = '',
    List<String> collapsed = const [],
    int? maxDepth,
    bool followLinks = false,
  }) => scanIntoCache(
    db,
    path(relative),
    DiskScanner(
      collapsedDirs: collapsed,
      maxDepth: maxDepth,
      followLinks: followLinks,
    ),
  );

  ScanRecord get stored => db.findScanContaining(root)!;

  FileEntry entry(String relative) =>
      db.getEntry(stored.id, p.normalize(path(relative)))!;

  /// What the system's own tool reports for a path.
  int du(String relative) {
    final result = Process.runSync('du', ['-sk', p.normalize(path(relative))]);
    return int.parse((result.stdout as String).split('\t').first) * 1024;
  }

  /// Checks that every stored folder is as large as `du` says, that the
  /// entries of a folder add up to it, and that nothing is stored that is
  /// not on the disk.
  void expectMatchesDisk() {
    void visit(FileEntry folder) {
      expect(folder.size, du(folder.path), reason: folder.path);
      if (folder.isCollapsed) return;
      final children = db.queryEntries(
        scanId: stored.id,
        parentPath: folder.path,
      );
      expect(
        children.map((child) => child.name).toSet(),
        Directory(folder.path)
            .listSync(followLinks: false)
            .where((entity) => entity is! Link)
            .map((entity) => p.basename(entity.path))
            .toSet(),
        reason: folder.path,
      );
      if (Platform.isMacOS) {
        final sum = children.fold<int>(0, (sum, child) => sum + child.size);
        expect(sum, folder.size, reason: 'children of ${folder.path}');
      }
      children.where((child) => child.isDirectory).forEach(visit);
    }

    visit(entry(''));
    expect(stored.totalSize, entry('').size);
  }
}
