import 'package:args/command_runner.dart';
import 'package:nocterm/nocterm.dart';

import '../config.dart';
import '../display/tui_app.dart';
import 'open_cache.dart';
import 'target_path.dart';

/// Launches an interactive TUI for exploring disk usage.
class TuiCommand extends Command<void> {
  @override
  final name = 'tui';

  @override
  final description = 'Interactive terminal UI to explore disk usage.';

  @override
  Future<void> run() async {
    final absPath = targetPathOf(argResults!);

    // Opening a folder updates the cache. While a background scan is writing,
    // skip that instead of freezing the UI.
    final db = openCache(
      busyTimeout: const Duration(milliseconds: 50),
    );
    final config = AnalyzerConfig.load();

    final scan = findScanOrExplain(db, absPath);
    if (scan == null) {
      db.close();
      return;
    }

    runApp(DiskUsageApp(
      db: db,
      scanId: scan.id,
      rootPath: absPath,
      config: config,
    ));
  }
}
