import 'dart:io';

import 'package:disk_analyzer_cli/disk_analyzer_cli.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import 'support/disk_fixture.dart';

void main() {
  late DiskFixture disk;

  setUp(() => disk = DiskFixture());
  tearDown(() => disk.dispose());

  DirectoryChanges refresh(String relative) =>
      disk.db.refreshDirectory(disk.stored.id, disk.path(relative));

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
      ..hardLink('a/data.bin', 'b/link.bin')
      ..hardLink('a/data.bin', 'b/node_modules/link.bin');
    await disk.scan(collapsed: ['node_modules']);
    expect(disk.stored.totalSize, 1 << 20);

    await disk.scan(relative: 'b', collapsed: ['node_modules']);
    expect(disk.stored.totalSize, 1 << 20);
    expect(disk.entry('b/link.bin').isDuplicate, isTrue);

    // The folder that is charged for the data stays charged, no matter how
    // often it is scanned.
    for (var i = 0; i < 3; i++) {
      await disk.scan(relative: 'a');
      expect(disk.stored.totalSize, 1 << 20);
    }
  });

  test('shared data is charged to another name when one is deleted', () async {
    disk
      ..write('a/data.bin', 1 << 20)
      ..write('b/other.bin', 10)
      ..write('c/other.bin', 10)
      ..hardLink('a/data.bin', 'b/link.bin')
      ..hardLink('a/data.bin', 'c/link.bin');
    await disk.scan();

    Directory(disk.path('a')).deleteSync(recursive: true);
    refresh('');
    refresh('b');
    refresh('c');
    expect(disk.entry('b/link.bin').size, 1 << 20);
    expect(disk.entry('c/link.bin').isDuplicate, isTrue);
    expect(disk.stored.totalSize, disk.du(''));

    disk.hardLink('c/link.bin', 'c/again.bin');
    File(disk.path('b/link.bin')).deleteSync();
    refresh('b');
    await disk.scan(relative: 'c');
    expect(disk.stored.totalSize, disk.du(''));
  });

  test('the number of duplicates follows rescans and deletions', () async {
    disk
      ..write('a/data.bin', 1 << 20)
      ..write('b/nested/other.bin', 10)
      ..hardLink('a/data.bin', 'b/one.bin')
      ..hardLink('a/data.bin', 'b/nested/two.bin');
    void expectDuplicates(int count) {
      expect(disk.stored.duplicateFiles, count);
      expect(disk.stored.duplicateBytes, count << 20);
    }

    await disk.scan();
    expectDuplicates(2);

    File(disk.path('b/nested/two.bin')).deleteSync();
    await disk.scan(relative: 'b/nested');
    expectDuplicates(1);

    disk.hardLink('a/data.bin', 'b/three.bin');
    refresh('b');
    expectDuplicates(2);

    Directory(disk.path('b')).deleteSync(recursive: true);
    refresh('');
    expectDuplicates(0);
  });

  test('folders that became readable are no longer reported', () async {
    disk
      ..write('scanned/data.bin', 10000)
      ..write('node_modules/x/index.js', 10000)
      ..write('opened/keep.bin', 10000);
    Directory(disk.path('opened/empty')).createSync();
    const locked = ['scanned', 'node_modules/x', 'opened/empty'];
    disk.run('chmod', ['000', ...locked]);
    await disk.scan(collapsed: ['node_modules']);
    expect(disk.stored.unreadableDirs, 3);

    disk.run('chmod', ['755', ...locked]);
    await disk.scan(relative: 'scanned');
    expect(disk.stored.unreadableDirs, 2);
    await disk.scan(relative: 'node_modules', collapsed: ['node_modules']);
    expect(disk.stored.unreadableDirs, 1);
    refresh('opened/empty');
    expect(disk.stored.unreadableDirs, 0);
    expect(disk.entry('opened/empty').isUnreadable, isFalse);
    disk.expectMatchesDisk();
  });

  test('a link created after the scan is counted once', () async {
    disk
      ..write('a/data.bin', 1 << 20)
      ..write('b/other.bin', 10);
    await disk.scan();

    disk.hardLink('a/data.bin', 'b/link.bin');
    refresh('b');
    refresh('a');
    expect(disk.stored.totalSize, disk.du(''));
  });

  test('opening a folder keeps the links that a scan followed', () async {
    disk
      ..write('../outside/data.bin', 1 << 20)
      ..symlink('../outside', 'linked');
    await disk.scan(followLinks: true);
    final before = disk.stored;

    refresh('');
    expect(disk.stored.totalSize, before.totalSize);

    // What is behind the link does not belong below the root of the scan.
    final again = await scanIntoCache(
      disk.db,
      disk.path('linked'),
      DiskScanner(),
      scanId: before.id,
    );
    expect(again.isMerged, isFalse);
    expect(disk.db.getScan(before.id)!.totalSize, before.totalSize);

    Link(disk.path('linked')).deleteSync();
    refresh('');
    expect(disk.db.getScan(before.id)!.dirCount, 0);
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
      ..symlink('/usr', 'folder/link');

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

  test('the cache is smaller than the file names in it', () async {
    var nameBytes = 0;
    for (var i = 0; i < 6000; i++) {
      final name = 'component_number_$i.dart';
      disk.write('some_module_${i ~/ 40}/lib/src/$name', 1);
      nameBytes += name.length;
    }
    await disk.scan();
    // Closing moves the write-ahead log into the database file.
    disk.db.close();
    expect(File(disk.dbPath).lengthSync(), lessThan(nameBytes));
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
