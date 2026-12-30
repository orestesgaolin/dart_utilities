import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/disk_fixture.dart';

void main() {
  late DiskFixture disk;

  setUp(() => disk = DiskFixture());
  tearDown(() => disk.dispose());

  Future<Process> start(List<String> arguments) => Process.start(
    Platform.resolvedExecutable,
    ['run', 'bin/disk_analyzer_cli.dart', ...arguments],
    environment: {
      'HOME': p.dirname(disk.root),
      'PUB_CACHE':
          Platform.environment['PUB_CACHE'] ??
          p.join(Platform.environment['HOME']!, '.pub-cache'),
    },
  );

  Future<String> cli(List<String> arguments) async {
    final process = await start(arguments);
    final output = await process.stdout.transform(utf8.decoder).join();
    final errors = await process.stderr.transform(utf8.decoder).join();
    expect(await process.exitCode, 0, reason: '$output$errors');
    return output;
  }

  test('scan, show and delete agree on what is there', () async {
    disk
      ..write('keep/data.bin', 1 << 20)
      ..write('drop/data.bin', 3 << 20)
      ..write('precious.bin', 2 << 20)
      ..run('ln', ['-s', 'precious.bin', 'link'])
      ..run('ln', ['-s', disk.root, '../alias']);

    expect(await cli(['scan', disk.root]), contains('Total size:  6.0 MB'));
    // The same folder is found through a symbolic link as well.
    expect(
      await cli(['show', disk.path('../alias')]),
      stringContainsInOrder(['6.0 MB', 'drop', '3.0 MB', 'keep', '1.0 MB']),
    );

    expect(
      await cli(['delete', '--force', disk.path('drop')]),
      contains('Freed: 3.0 MB'),
    );
    final shown = await cli(['show', disk.root]);
    expect(shown, contains('Total size:  3.0 MB'));
    expect(shown, isNot(contains('drop')));

    // Deleting a link neither frees nor touches what it points at.
    expect(
      await cli(['delete', '--force', disk.path('link')]),
      contains('Freed: 0 B'),
    );
    expect(File(disk.path('precious.bin')).lengthSync(), 2 << 20);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
