import 'dart:io';

import 'package:disk_analyzer_cli/disk_analyzer_cli.dart';
import 'package:disk_analyzer_cli/src/scanner/directory_lister.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import 'support/disk_fixture.dart';

void main() {
  late DiskFixture disk;

  setUp(() => disk = DiskFixture());
  tearDown(() => disk.dispose());

  DirectoryChanges refresh(String relative) {
    final lister = DirectoryLister();
    try {
      return disk.db.refreshDirectory(
        disk.stored.id,
        relative.isEmpty ? disk.root : disk.path(relative),
        lister,
      );
    } finally {
      lister.dispose();
    }
  }

  test('scanning a subfolder again updates all folders above it', () async {
    disk
      ..write('a/b/deep.bin', 1000)
      ..write('a/sibling.bin', 5000)
      ..write('other.bin', 50);
    await disk.scan();

    disk.write('a/b/deep.bin', 100000);
    disk.write('a/b/new/file.bin', 100000);
    final grown = await disk.scan(relative: 'a/b');
    expect(grown.isMerged, isTrue);
    disk.expectMatchesDisk();
    expect(disk.stored.fileCount, 4);
    expect(disk.stored.dirCount, 3);

    Directory(disk.path('a/b/new')).deleteSync(recursive: true);
    disk.write('a/b/deep.bin', 1);
    await disk.scan(relative: 'a/b');
    disk.expectMatchesDisk();
    expect(disk.stored.dirCount, 2);
    expect(disk.db.getAllScans(), hasLength(1));
  });

  test('scanning a subfolder again does not count its links twice', () async {
    disk.write('a/data.bin', 1 << 20);
    Directory(disk.path('b/node_modules')).createSync(recursive: true);
    disk
      ..run('ln', ['a/data.bin', 'b/link.bin'])
      ..run('ln', ['a/data.bin', 'b/node_modules/link.bin']);
    await disk.scan(collapsed: ['node_modules']);
    expect(disk.stored.totalSize, 1 << 20);

    await disk.scan(relative: 'b', collapsed: ['node_modules']);
    expect(disk.stored.totalSize, 1 << 20);
    expect(disk.entry('b/link.bin').isDuplicate, isTrue);

    // The folder that is charged for the data can be scanned again as well.
    await disk.scan(relative: 'a');
    expect(disk.stored.totalSize, 1 << 20);
  });

  test('a folder below a collapsed one brings in the collapsed one', () async {
    disk
      ..write('node_modules/x/index.js', 20000)
      ..write('node_modules/y/index.js', 30000);
    await disk.scan(collapsed: ['node_modules']);

    final result = await disk.scan(relative: 'node_modules/x');

    expect(result.scannedPath, disk.path('node_modules'));
    disk.expectMatchesDisk();
    expect(disk.entry('node_modules/y/index.js').size, greaterThan(0));
  });

  test('opening a folder catches up with the disk', () async {
    disk
      ..write('folder/stays.bin', 10000)
      ..write('folder/grows.bin', 10000)
      ..write('folder/goes.bin', 1 << 20)
      ..write('folder/old/nested/data.bin', 1 << 20);
    await disk.scan();

    File(disk.path('folder/goes.bin')).deleteSync();
    Directory(disk.path('folder/old')).deleteSync(recursive: true);
    disk
      ..write('folder/grows.bin', 100000)
      ..write('folder/added.bin', 5000)
      ..run('ln', ['-s', '/usr', 'folder/link']);

    expect(refresh('folder').unknownFolders, isEmpty);
    disk.expectMatchesDisk();
    expect(disk.stored.fileCount, 3);
    expect(disk.stored.dirCount, 1);

    // Unknown folders are offered, but not invented a size for.
    disk.write('folder/unknown/data.bin', 1 << 20);
    final before = disk.stored.totalSize;
    expect(refresh('folder').unknownFolders, {'unknown'});
    expect(disk.stored.totalSize, before);
  });

  test('opening a collapsed folder does not change its total', () async {
    disk
      ..write('.git/HEAD', 5000)
      ..write('.git/objects/pack', 1 << 20);
    await disk.scan(collapsed: ['.git']);
    final before = disk.entry('.git').size;

    final changes = refresh('.git');

    expect(changes.unknownFolders, {'objects'});
    expect(changes.unsavedFiles.single.name, 'HEAD');
    expect(disk.entry('.git').size, before);
  });

  test('a new scan replaces the ones it covers', () async {
    disk
      ..write('a/file', 10)
      ..write('b/file', 10);
    await disk.scan(relative: 'a');
    await disk.scan(relative: 'b');
    expect(disk.db.getAllScans(), hasLength(2));

    await disk.scan();
    await disk.scan();
    expect(disk.db.getAllScans().single.rootPath, disk.root);
  });

  test('takes a tenth of the space of the previous format', () async {
    // The previous format needed 617 bytes per entry in a real project tree.
    for (var i = 0; i < 6000; i++) {
      disk.write('some_module_${i ~/ 40}/lib/src/component_number_$i.dart', 1);
    }
    final result = await disk.scan();
    disk.db.close();
    final entries = result.tree.fileCount + result.tree.dirCount;
    expect(File(disk.dbPath).lengthSync() / entries, lessThan(61));
    disk.db = DiskDatabase.open(disk.dbPath);
  });

  test('a cache of a previous version is discarded', () {
    disk.db.close();
    File(disk.dbPath).deleteSync();
    sqlite3.open(disk.dbPath)
      ..execute('CREATE TABLE scans (id INTEGER PRIMARY KEY, root_path TEXT)')
      ..execute("INSERT INTO scans VALUES (1, '/')")
      ..userVersion = 1
      ..close();

    disk.db = DiskDatabase.open(disk.dbPath);
    expect(disk.db.discardedBytes, greaterThan(0));
    expect(disk.db.getAllScans(), isEmpty);
  });
}
