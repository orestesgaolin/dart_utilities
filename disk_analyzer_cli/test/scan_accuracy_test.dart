import 'dart:io';

import 'package:disk_analyzer_cli/disk_analyzer_cli.dart';
import 'package:disk_analyzer_cli/src/scanner/directory_lister.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/disk_fixture.dart';

void main() {
  late DiskFixture disk;

  setUp(() => disk = DiskFixture());
  tearDown(() => disk.dispose());

  test('sizes agree with du, including hidden and unusual names', () async {
    disk
      ..write('.hidden/.cache/data.bin', 50000)
      ..write('.dotfile', 9000)
      ..write('a/b/c/d/deep.bin', 123456)
      ..write('a/empty.txt', 0)
      ..write('zażółć gęślą 📊/naïve file.txt', 5000)
      ..write("it's\nodd/new\nline", 100);
    for (var i = 0; i < 3000; i++) {
      disk.write('many/file_$i.txt', i % 5 == 0 ? 4097 : 10);
    }
    // A sparse file occupies far less than its length.
    File(disk.path('sparse')).openSync(mode: FileMode.write)
      ..truncateSync(50 << 20)
      ..closeSync();

    final result = await disk.scan();

    disk.expectMatchesDisk();
    expect(result.tree.fileCount, 3007);
    expect(result.tree.dirCount, 9);
  });

  test('hard links are counted once, even in collapsed folders', () async {
    disk
      ..write('b/original.bin', 1 << 20)
      ..write('node_modules/keep.txt', 10);
    Directory(disk.path('a')).createSync();
    disk
      ..hardLink('b/original.bin', 'a/link.bin')
      ..hardLink('b/original.bin', 'b/again.bin')
      ..hardLink('b/original.bin', 'node_modules/link.bin');

    await disk.scan(collapsed: ['node_modules']);

    expect(disk.stored.totalSize, disk.du(''));
    expect(disk.stored.duplicateFiles, 3);
    expect(disk.stored.duplicateBytes, 3 << 20);
    // The first path pays, the others are shown as duplicates.
    expect(disk.entry('a/link.bin').size, 1 << 20);
    expect(disk.entry('b/original.bin').isDuplicate, isTrue);
    expect(disk.entry('b/original.bin').size, 0);
  });

  test('APFS clones are counted once', () async {
    disk
      ..write('original.bin', 4 << 20)
      ..run('cp', ['-c', 'original.bin', 'clone.bin'])
      ..run('cp', ['-c', 'clone.bin', 'clone of clone.bin'])
      // Equal content alone does not make files share their space.
      ..write('copy.bin', 4 << 20);

    await disk.scan();

    // `du` counts every clone, so it cannot serve as the reference here.
    expect(disk.stored.totalSize, 8 << 20);
    expect(disk.stored.duplicateBytes, 8 << 20);
  }, testOn: 'mac-os');

  test('symbolic links add nothing', () async {
    disk
      ..write('real/data.bin', 1 << 20)
      ..symlink('real/data.bin', 'to_file')
      ..symlink('real', 'to_dir')
      ..symlink('..', 'real/cycle')
      ..symlink('/usr', 'outside')
      ..symlink('nowhere', 'dangling');

    await disk.scan();
    disk.expectMatchesDisk();
    expect(disk.stored.fileCount, 1);
  });

  test('followed links only add what is outside, and only once', () async {
    disk
      ..write('../outside/nested/data.bin', 1 << 20)
      ..write('inside/data.bin', 1 << 20)
      ..symlink('inside', 'to_inside')
      ..symlink('..', 'to_parent')
      ..symlink('../outside', 'a_outside')
      ..symlink('../outside', 'b_outside')
      ..symlink('../../outside/nested', 'inside/nested');

    final result = await disk.scan(followLinks: true);
    expect(result.tree.fileCount, 2);
  });

  test('details that are not stored still count', () async {
    disk
      ..write('.git/objects/ab/pack', 300000)
      ..write('src/a/b/c/file', 70000);

    await disk.scan(collapsed: ['.git'], maxDepth: 1);

    disk.expectMatchesDisk();
    expect(disk.stored.fileCount, 2);
    expect(disk.entry('.git').isCollapsed, isTrue);
    expect(disk.entry('src/a').isCollapsed, isTrue);
  });

  test('unreadable folders are reported and do not stop the scan', () async {
    disk
      ..write('readable/data.bin', 20000)
      ..write('secret/data.bin', 20000)
      ..run('chmod', ['000', 'secret']);

    final result = await disk.scan();

    expect(result.tree.unreadableSamples, [disk.path('secret')]);
    expect(disk.stored.unreadableDirs, 1);
    expect(disk.entry('secret').isUnreadable, isTrue);
    expect(disk.entry('readable').size, disk.du('readable'));
  }, skip: Platform.environment['USER'] == 'root' ? 'root reads all' : false);

  test('a scan of a whole volume accounts for hidden space', () async {
    final image = '${disk.root}/../volume.dmg';
    disk.run('hdiutil', [
      'create', '-size', '40m', '-fs', 'APFS', '-volname', 'Test', image, //
    ]);
    final mount = disk.path('mounted');
    disk.run('hdiutil', ['attach', image, '-nobrowse', '-mountpoint', mount]);
    addTearDown(() => Process.runSync('hdiutil', ['detach', '-force', mount]));
    disk
      ..write('mounted/visible.bin', 2 << 20)
      ..write('mounted/deleted.bin', 5 << 20)
      ..write('own.bin', 1 << 20)
      ..run('sync', []);
    // The file is gone from its folder, but its space stays in use for as
    // long as it is open.
    final open = File(disk.path('mounted/deleted.bin')).openSync();
    addTearDown(open.closeSync);
    File(disk.path('mounted/deleted.bin')).deleteSync();

    // Seen from outside, a mounted volume does not add to the folder.
    final outside = await disk.scan();
    expect(outside.scan.totalSize, 1 << 20);
    expect(outside.scan.hiddenSize, isNull);

    final volume = await disk.scan(relative: 'mounted');
    expect(volume.isMerged, isFalse);
    expect(volume.scan.volume!.used, greaterThan(7 << 20));
    expect(volume.scan.hiddenSize, greaterThan(5 << 20));
  }, testOn: 'mac-os');

  test('folders that show the whole disk again are left out', () {
    final lister = DirectoryLister();
    addTearDown(lister.dispose);
    final entered = <String>{};
    for (final folder in ['/', '/System/Volumes']) {
      lister.list(folder, (entry) {
        if (entry.kind != EntryKind.directory || entry.isMountPoint) return;
        entered.add(p.join(folder, entry.name));
      });
    }
    expect(entered, containsAll(['/System', '/Users', '/private']));
    expect(
      entered.intersection({
        '/.nofollow',
        '/.resolve',
        '/.vol',
        '/dev',
        '/System/Volumes/Data',
      }),
      isEmpty,
    );
  }, testOn: 'mac-os');

  test('a stopped scan keeps what it found', () async {
    // Large enough to be still running at the first progress report.
    const folder = '/System/Library';
    final scanner = DiskScanner();
    final result = await scanIntoCache(
      disk.db,
      folder,
      scanner,
      onProgress: (_) => scanner.cancel(),
    );
    expect(result.scan.isPartial, isTrue);
    expect(result.scan.fileCount, greaterThan(0));
    expect(
      disk.db.queryEntries(scanId: result.scan.id, parentPath: folder),
      isNotEmpty,
    );
  }, testOn: 'mac-os');
}
