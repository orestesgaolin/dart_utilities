import 'dart:io';

import 'package:disk_analyzer_cli/disk_analyzer_cli.dart';
import 'package:nocterm/nocterm.dart' show Size;
import 'package:nocterm/nocterm_test.dart' hide isEmpty, isNotEmpty;
import 'package:test/test.dart';

import 'support/disk_fixture.dart';

void main() {
  late DiskFixture disk;

  setUp(() => disk = DiskFixture());
  tearDown(() => disk.dispose());

  Future<void> open(NoctermTester tester) => tester.pumpComponent(
    DiskUsageApp(
      db: disk.db,
      scanId: disk.stored.id,
      rootPath: disk.root,
      config: AnalyzerConfig(collapsedDirs: ['node_modules']),
    ),
  );

  /// The line of the screen that shows [text].
  String line(NoctermTester tester, String text) => tester
      .renderToString(showBorders: false)
      .split('\n')
      .firstWhere((line) => line.contains(text), orElse: () => '');

  Future<void> waitFor(
    NoctermTester tester,
    bool Function() condition,
  ) async {
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('Timed out:\n${tester.renderToString()}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await tester.pump();
    }
  }

  test('shows deleted files as gone and scans new folders', () async {
    disk
      ..write('big/data.bin', 3 << 20)
      ..write('small/data.bin', 1 << 20)
      ..write('small/doomed.bin', 1 << 20)
      ..run('ln', ['big/data.bin', 'small/link.bin'])
      ..run('ln', ['-s', '/usr', 'link_to_dir']);
    await disk.scan();

    await testNocterm('browse', (tester) async {
      await open(tester);
      expect(line(tester, 'Total:'), contains('5.0 MB'));
      expect(line(tester, 'duplicates'), contains('3.0 MB'));
      expect(line(tester, 'big'), contains('3.0 MB'));
      expect(line(tester, 'link_to_dir'), isEmpty);

      File(disk.path('small/doomed.bin')).deleteSync();
      disk.write('small/new/data.bin', 2 << 20);
      await tester.sendArrowDown();
      await tester.sendEnter();
      expect(line(tester, 'doomed.bin'), isEmpty);
      expect(line(tester, 'Total:'), contains('1.0 MB'));
      expect(line(tester, 'link.bin'), contains('0 B'));
      expect(line(tester, 'new'), contains('?'));

      // Scan the new folder in the background, as with the "a" shortcut.
      await tester.sendKey(LogicalKey.keyA);
      await waitFor(
        tester,
        () => line(tester, 'Total:').contains('3.0 MB'),
      );
      expect(line(tester, ' new '), contains('2.0 MB'));

      await tester.sendArrowLeft();
      expect(line(tester, 'Total:'), contains('6.0 MB'));
    }, size: const Size(110, 30));
    expect(disk.stored.totalSize, disk.du(''));
  });
}
