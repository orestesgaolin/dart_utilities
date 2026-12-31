import 'dart:async';
import 'dart:io';

import 'package:nocterm/nocterm.dart';
import 'package:path/path.dart' as p;

import '../config.dart';
import '../paths.dart';
import '../display/scan_notes.dart';
import '../display/size_formatter.dart';
import '../display/treemap_view.dart';
import '../scanner/scan_worker.dart';
import '../storage/database.dart';
import '../storage/models.dart';

/// Interactive TUI app for exploring disk usage.
class DiskUsageApp extends StatefulComponent {
  const DiskUsageApp({
    required this.db,
    required this.scanId,
    required this.rootPath,
    required this.config,
    super.key,
  });

  final DiskDatabase db;
  final int scanId;
  final String rootPath;
  final AnalyzerConfig config;

  @override
  State<DiskUsageApp> createState() => _DiskUsageAppState();
}

class _DiskUsageAppState extends State<DiskUsageApp> {
  late List<String> _pathStack;
  List<FileEntry> _entries = [];

  /// Folders among [_entries] that are on the disk but not part of the scan.
  final _unscannedPaths = <String>{};
  int _selectedIndex = 0;
  FileEntry? _currentEntry;

  /// Totals of the whole scan that is being browsed.
  ScanRecord? _scan;
  final _scrollController = ScrollController();
  final _collapsedDirController = TextEditingController();

  /// Status message shown in the header.
  String? _statusMessage;

  /// Queue of folder paths waiting to be scanned.
  final _scanQueue = <String>[];

  /// Path currently being scanned (null if idle).
  String? _activeScanPath;

  /// Whether the settings panel is visible.
  bool _showSettings = false;

  /// Whether the treemap view is visible.
  bool _showTreemap = false;

  /// Key to access the treemap state for keyboard navigation.
  final _treemapKey = GlobalKey<TreemapViewState>();

  /// Selected index within the settings panel.
  int _settingsIndex = 0;

  /// Whether the settings panel is prompting for a new ignored folder name.
  bool _isAddingCollapsedDir = false;

  /// Status message shown within the settings panel.
  String? _settingsStatusMessage;

  @override
  void initState() {
    super.initState();
    _pathStack = [component.rootPath];

    _loadEntries(component.rootPath);
  }

  /// Loads entries for [path]. If [selectPath] is given, the entry with that
  /// path will be selected (useful to keep focus after a rescan moves items).
  void _loadEntries(String path, {String? selectPath}) {
    // Files and folders may have been added or deleted since the scan.
    final changes = component.db.refreshDirectory(component.scanId, path);

    _scan = component.db.getScan(component.scanId);
    _currentEntry = component.db.getEntry(component.scanId, path);
    final unknownFolders = changes.unknownFolders.toList()..sort();
    final unsavedFiles = changes.unsavedFiles.toList()
      ..sort((a, b) => b.size.compareTo(a.size));

    _unscannedPaths
      ..clear()
      ..addAll(unknownFolders.map((name) => joinPath(path, name)));
    _entries = [
      ...component.db.queryEntries(scanId: component.scanId, parentPath: path),
      for (final folder in _unscannedPaths)
        FileEntry(path: folder, isDirectory: true, size: 0),
      ...unsavedFiles,
    ];

    // Restore selection to the requested path, or reset to top
    if (selectPath != null) {
      final idx = _entries.indexWhere((e) => e.path == selectPath);
      _selectedIndex = idx >= 0 ? idx : 0;
    } else {
      _selectedIndex = 0;
    }
    if (_selectedIndex == 0) {
      _scrollController.jumpTo(0);
    } else {
      _scrollToSelected();
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    _collapsedDirController.dispose();
    super.dispose();
  }

  void _scrollToSelected() {
    _scrollController.ensureIndexVisible(index: _selectedIndex);
  }

  String get _currentPath => _pathStack.last;

  void _navigateInto(String path) {
    setState(() {
      _pathStack.add(path);
      _loadEntries(path);
    });
  }

  void _navigateBack() {
    if (_pathStack.length <= 1) return;
    final leavingPath = _currentPath;
    setState(() {
      _pathStack.removeLast();
      _loadEntries(_currentPath, selectPath: leavingPath);
    });
  }

  /// Enqueue the selected folder for scanning.
  void _scanSelected() {
    if (_entries.isEmpty) return;
    final entry = _entries[_selectedIndex];
    if (!entry.isDirectory) return;
    _enqueueScan(entry.path);
  }

  /// Enqueue all unscanned directories in the current view.
  void _scanAllUnscanned() {
    _unscannedPaths.forEach(_enqueueScan);
  }

  /// Add a path to the scan queue (deduplicating).
  void _enqueueScan(String path) {
    if (path == _activeScanPath || _scanQueue.contains(path)) return;
    _scanQueue.add(path);
    if (_activeScanPath == null) {
      _processScans();
    } else {
      _showScanStatus(p.basename(_activeScanPath!));
    }
  }

  /// Open the selected entry in Finder.
  void _openInFinder() {
    if (_entries.isEmpty) return;
    final entry = _entries[_selectedIndex];
    _openPathInFinder(entry.path, entry.isDirectory);
  }

  /// Open [path] in Finder (its parent directory if it's a file).
  void _openPathInFinder(String path, bool isDirectory) {
    final target = isDirectory ? path : p.dirname(path);
    Process.start('open', [target], mode: ProcessStartMode.detached);
  }

  void _showScanStatus(String active) => setState(() {
    _statusMessage = [
      '\u{1f50d} $active',
      if (_scanQueue.isNotEmpty) '\u{23f3} ${_scanQueue.length} queued',
    ].join('  \u{00b7}  ');
  });

  /// Scans the queued folders one after the other in the background.
  Future<void> _processScans() async {
    while (mounted && _scanQueue.isNotEmpty) {
      final path = _scanQueue.removeAt(0);
      final name = p.basename(path);
      _activeScanPath = path;
      _showScanStatus(name);

      String outcome;
      try {
        final totals = await scanInBackground(
          dbPath: component.db.dbPath,
          targetPath: path,
          scanId: component.scanId,
          collapsedDirs: component.config.collapsedDirs,
          onProgress: (progress) {
            if (!mounted) return;
            _showScanStatus(
              '$name: ${progress.filesScanned} files, '
              '${SizeFormatter.format(progress.bytesScanned)}',
            );
          },
        );
        outcome =
            '\u{2705} $name: ${SizeFormatter.format(totals.size)} '
            '(${totals.fileCount} files)';
      } catch (error) {
        outcome = '\u{26a0}\u{fe0f}  $name: $error';
      }
      if (!mounted) return;

      setState(() {
        _statusMessage = outcome;
        // Sizes of all folders above the scanned one may have changed.
        _loadEntries(
          _currentPath,
          selectPath: _entries.isEmpty ? null : _entries[_selectedIndex].path,
        );
      });
      if (_showTreemap) _treemapKey.currentState?.refresh();
      // Leave the last result on the screen for a moment.
      if (_scanQueue.isEmpty) {
        await Future<void>.delayed(const Duration(seconds: 2));
      }
    }
    _activeScanPath = null;
    if (mounted) setState(() => _statusMessage = null);
  }

  @override
  Component build(BuildContext context) {
    final currentSize = _currentEntry?.size ?? _scan?.totalSize ?? 0;

    return Focusable(
      focused: true,
      onKeyEvent: (event) {
        // Settings panel key handling
        if (_showSettings) {
          return _handleSettingsKey(event);
        }

        // Treemap view key handling
        if (_showTreemap) {
          return _handleTreemapKey(event);
        }

        if (event.logicalKey == LogicalKey.keyQ ||
            event.logicalKey == LogicalKey.escape && _pathStack.length <= 1) {
          shutdownApp();
          return true;
        }
        if (event.logicalKey == LogicalKey.arrowUp) {
          setState(() {
            if (_selectedIndex > 0) _selectedIndex--;
          });
          _scrollToSelected();
          return true;
        }
        if (event.logicalKey == LogicalKey.arrowDown) {
          setState(() {
            if (_selectedIndex < _entries.length - 1) _selectedIndex++;
          });
          _scrollToSelected();
          return true;
        }
        if (event.logicalKey == LogicalKey.enter ||
            event.logicalKey == LogicalKey.arrowRight) {
          if (_entries.isNotEmpty && _entries[_selectedIndex].isDirectory) {
            _navigateInto(_entries[_selectedIndex].path);
          }
          return true;
        }
        if (event.logicalKey == LogicalKey.arrowLeft) {
          _navigateBack();
          return true;
        }
        // s = scan selected
        if (event.logicalKey == LogicalKey.keyS) {
          _scanSelected();
          return true;
        }
        // a = scan all unscanned in the current view
        if (event.logicalKey == LogicalKey.keyA) {
          _scanAllUnscanned();
          return true;
        }
        if (event.logicalKey == LogicalKey.keyR) {
          setState(() => _loadEntries(_currentPath));
          return true;
        }
        // o = open in Finder
        if (event.logicalKey == LogicalKey.keyO &&
            !event.isShiftPressed &&
            !event.isMetaPressed &&
            !event.isControlPressed) {
          _openInFinder();
          return true;
        }
        // t = toggle treemap view
        if (event.logicalKey == LogicalKey.keyT) {
          setState(() => _showTreemap = true);
          return true;
        }
        // , = open settings
        if (event.logicalKey == LogicalKey.comma) {
          setState(() {
            _showSettings = true;
            _settingsIndex = 0;
          });
          return true;
        }
        if (event.logicalKey == LogicalKey.pageUp) {
          setState(() {
            _selectedIndex = (_selectedIndex - 20).clamp(
              0,
              _entries.length - 1,
            );
          });
          _scrollToSelected();
          return true;
        }
        if (event.logicalKey == LogicalKey.pageDown) {
          setState(() {
            _selectedIndex = (_selectedIndex + 20).clamp(
              0,
              _entries.length - 1,
            );
          });
          _scrollToSelected();
          return true;
        }
        if (event.logicalKey == LogicalKey.home) {
          setState(() => _selectedIndex = 0);
          _scrollToSelected();
          return true;
        }
        if (event.logicalKey == LogicalKey.end) {
          setState(() => _selectedIndex = _entries.length - 1);
          _scrollToSelected();
          return true;
        }
        if (event.logicalKey == LogicalKey.backspace ||
            event.logicalKey == LogicalKey.escape) {
          _navigateBack();
          return true;
        }
        return false;
      },
      child: Container(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildHeader(currentSize),
            Divider(style: DividerStyle.single, color: Colors.gray),
            Expanded(
              child: _showSettings
                  ? _buildSettingsPanel()
                  : _showTreemap
                  ? TreemapView(
                      key: _treemapKey,
                      db: component.db,
                      scanId: component.scanId,
                      rootPath: _currentPath,
                      totalSize: currentSize,
                      onNavigate: _navigateInto,
                    )
                  : _entries.isEmpty
                  ? Center(
                      child: Text(
                        'No entries found',
                        style: TextStyle(color: Colors.gray),
                      ),
                    )
                  : ListView.builder(
                      controller: _scrollController,
                      keyboardScrollable: false,
                      itemExtent: 1,
                      itemCount: _entries.length,
                      itemBuilder: (context, index) {
                        return _buildEntryRow(
                          _entries[index],
                          index,
                          currentSize,
                        );
                      },
                    ),
            ),
            Divider(style: DividerStyle.single, color: Colors.gray),
            _buildFooter(),
          ],
        ),
      ),
    );
  }

  Component _buildHeader(int currentSize) {
    final breadcrumb = _pathStack.length > 1
        ? _pathStack
              .map(p.basename)
              .join(' \u{203a} ')
        : _currentPath;
    final scan = _scan;
    final notes = scan != null && scan.rootPath == _currentPath
        ? ScanNotes.summarize(scan)
        : null;

    return Padding(
      padding: EdgeInsets.symmetric(horizontal: 1),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(height: 1),
          Text(
            '\u{1f4ca} Disk Usage Explorer',
            style: TextStyle(fontWeight: FontWeight.bold, color: Colors.cyan),
          ),
          Text(
            breadcrumb,
            style: TextStyle(color: Colors.gray),
            overflow: TextOverflow.ellipsis,
            maxLines: 1,
          ),
          Text(
            'Total: ${SizeFormatter.format(currentSize)}  '
            '(${_entries.length} items)',
            style: TextStyle(color: Colors.white),
          ),
          if (notes != null)
            Text(
              notes,
              style: TextStyle(color: Colors.gray),
              overflow: TextOverflow.ellipsis,
              maxLines: 1,
            ),
          if (_statusMessage != null)
            Text(
              _statusMessage!,
              style: TextStyle(color: Colors.yellow),
              overflow: TextOverflow.ellipsis,
              maxLines: 1,
            ),
        ],
      ),
    );
  }

  Component _buildEntryRow(FileEntry entry, int index, int parentSize) {
    final isSelected = index == _selectedIndex;
    final isScanned = !_unscannedPaths.contains(entry.path);
    final isBeingScanned = entry.path == _activeScanPath;
    final isQueued = _scanQueue.contains(entry.path);

    final String icon;
    if (isBeingScanned) {
      icon = '\u{1f504}';
    } else if (isQueued) {
      icon = '\u{23f3}';
    } else if (entry.isUnreadable) {
      icon = '\u{1f512}';
    } else if (entry.isDuplicate) {
      icon = '\u{1f517}';
    } else if (entry.isDirectory) {
      icon = isScanned ? '\u{1f4c1}' : '\u{1f4c2}';
    } else {
      icon = '\u{1f4c4}';
    }
    final size = isScanned ? SizeFormatter.format(entry.size) : '?';
    final pct = parentSize > 0 && isScanned
        ? (entry.size / parentSize * 100)
        : 0.0;
    final pctStr = isScanned ? '${pct.toStringAsFixed(1)}%' : '  [?]';

    const barWidth = 20;
    final filled = parentSize > 0 && isScanned
        ? (entry.size / parentSize * barWidth).round().clamp(0, barWidth)
        : 0;
    final bar = isScanned
        ? '\u{2588}' * filled + '\u{2591}' * (barWidth - filled)
        : '\u{00b7}' * barWidth;

    final Color barColor;
    if (!isScanned) {
      barColor = Colors.brightBlack;
    } else if (pct > 50) {
      barColor = Colors.red;
    } else if (pct > 25) {
      barColor = Colors.yellow;
    } else if (pct > 10) {
      barColor = Colors.green;
    } else {
      barColor = Colors.gray;
    }

    final nameColor = !isScanned
        ? (isSelected ? Colors.yellow : Colors.brightBlack)
        : (isSelected ? Colors.cyan : Colors.white);

    final nameStyle = TextStyle(
      fontWeight: isSelected ? FontWeight.bold : null,
      color: nameColor,
    );

    final bgColor = isSelected ? Color.fromRGB(30, 50, 70) : null;

    final dirIndicator = entry.isDirectory
        ? (isScanned ? ' \u{25b8}' : ' \u{26a1}')
        : '';

    return Container(
      decoration: bgColor != null ? BoxDecoration(color: bgColor) : null,
      padding: EdgeInsets.symmetric(horizontal: 1),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final availableWidth = constraints.maxWidth - 2;
          final nameWidth = (availableWidth - 42).clamp(10, 200).toDouble();

          return Row(
            children: [
              Text('$icon '),
              SizedBox(
                width: nameWidth,
                child: Text(
                  '${entry.name}$dirIndicator',
                  style: nameStyle,
                  overflow: TextOverflow.ellipsis,
                  maxLines: 1,
                ),
              ),
              SizedBox(
                width: 10,
                child: Text(
                  size,
                  style: TextStyle(
                    color: isScanned ? Colors.white : Colors.brightBlack,
                  ),
                  textAlign: TextAlign.right,
                ),
              ),
              Text(' '),
              Text(bar, style: TextStyle(color: barColor)),
              Text(' '),
              SizedBox(
                width: 6,
                child: Text(
                  pctStr,
                  style: TextStyle(
                    color: isScanned ? Colors.gray : Colors.brightBlack,
                  ),
                  textAlign: TextAlign.right,
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  bool _handleTreemapKey(KeyboardEvent event) {
    // Close the treemap.
    if (event.logicalKey == LogicalKey.keyT ||
        event.logicalKey == LogicalKey.keyQ ||
        event.logicalKey == LogicalKey.escape) {
      setState(() => _showTreemap = false);
      return true;
    }
    // Navigate up the path stack.
    if (event.logicalKey == LogicalKey.backspace) {
      _navigateBack();
      return true;
    }
    final treemap = _treemapKey.currentState;
    if (treemap == null) return true;
    // Move highlight with arrow keys.
    if (treemap.moveHighlight(event.logicalKey)) {
      return true;
    }
    // Enter drills into the highlighted directory.
    if (event.logicalKey == LogicalKey.enter) {
      treemap.enterHighlighted();
      return true;
    }
    // s = scan/re-scan the highlighted directory.
    if (event.logicalKey == LogicalKey.keyS) {
      final hl = treemap.highlighted;
      if (hl != null && hl.isDirectory) _enqueueScan(hl.path);
      return true;
    }
    // o = open the highlighted item in Finder.
    if (event.logicalKey == LogicalKey.keyO) {
      final hl = treemap.highlighted;
      if (hl != null) _openPathInFinder(hl.path, hl.isDirectory);
      return true;
    }
    // r = reload the treemap from the database.
    if (event.logicalKey == LogicalKey.keyR) {
      treemap.refresh();
      return true;
    }
    return true; // Consume all keys in treemap mode
  }

  bool _handleSettingsKey(KeyboardEvent event) {
    final items = component.config.collapsedDirs;

    if (_isAddingCollapsedDir) {
      if (event.logicalKey == LogicalKey.escape) {
        _cancelAddingCollapsedDir();
      }
      return true;
    }

    if (event.logicalKey == LogicalKey.escape ||
        event.logicalKey == LogicalKey.comma ||
        event.logicalKey == LogicalKey.backspace) {
      setState(() {
        _showSettings = false;
        _settingsStatusMessage = null;
      });
      return true;
    }
    if (event.logicalKey == LogicalKey.arrowUp) {
      setState(() {
        if (_settingsIndex > 0) _settingsIndex--;
      });
      return true;
    }
    if (event.logicalKey == LogicalKey.arrowDown) {
      setState(() {
        if (_settingsIndex < items.length - 1) _settingsIndex++;
      });
      return true;
    }
    if (event.logicalKey == LogicalKey.enter ||
        event.logicalKey == LogicalKey.space) {
      _toggleSettingsItem(_settingsIndex);
      return true;
    }
    // 'a' to add a new collapsed dir
    if (event.logicalKey == LogicalKey.keyA) {
      _addCollapsedDir();
      return true;
    }
    // 'd' or delete to remove selected
    if (event.logicalKey == LogicalKey.keyD ||
        event.logicalKey == LogicalKey.delete) {
      _removeSettingsItem(_settingsIndex);
      return true;
    }
    if (event.logicalKey == LogicalKey.keyQ) {
      setState(() {
        _showSettings = false;
        _settingsStatusMessage = null;
      });
      return true;
    }
    return true; // Consume all keys in settings mode
  }

  void _toggleSettingsItem(int index) {
    final items = component.config.collapsedDirs;
    if (index < 0 || index >= items.length) return;
    setState(() {
      component.config.collapsedDirs.removeAt(index);
      _settingsStatusMessage = null;
      component.config.save();
    });
  }

  void _removeSettingsItem(int index) {
    final items = component.config.collapsedDirs;
    if (index < 0 || index >= items.length) return;
    setState(() {
      items.removeAt(index);
      if (_settingsIndex >= items.length && items.isNotEmpty) {
        _settingsIndex = items.length - 1;
      }
      _settingsStatusMessage = null;
      component.config.save();
    });
  }

  void _addCollapsedDir() {
    setState(() {
      _collapsedDirController.clear();
      _isAddingCollapsedDir = true;
      _settingsStatusMessage = null;
    });
  }

  void _cancelAddingCollapsedDir() {
    setState(() {
      _collapsedDirController.clear();
      _isAddingCollapsedDir = false;
      _settingsStatusMessage = null;
    });
  }

  void _submitCollapsedDir(String value) {
    final name = value.trim();
    if (name.isEmpty) {
      setState(() => _settingsStatusMessage = 'Enter a folder name.');
      return;
    }
    if (name.contains('/') || name.contains('\\')) {
      setState(() => _settingsStatusMessage = 'Use a folder name, not a path.');
      return;
    }

    final items = component.config.collapsedDirs;
    final existingIndex = items.indexOf(name);
    if (existingIndex >= 0) {
      setState(() {
        _settingsIndex = existingIndex;
        _settingsStatusMessage = '$name is already ignored.';
      });
      return;
    }

    setState(() {
      items.add(name);
      _settingsIndex = items.length - 1;
      _collapsedDirController.clear();
      _isAddingCollapsedDir = false;
      _settingsStatusMessage = 'Added $name.';
      component.config.save();
    });
  }

  Component _buildSettingsPanel() {
    final items = component.config.collapsedDirs;

    return Padding(
      padding: EdgeInsets.symmetric(horizontal: 2, vertical: 1),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '\u{2699}\u{fe0f}  Settings',
            style: TextStyle(fontWeight: FontWeight.bold, color: Colors.cyan),
          ),
          SizedBox(height: 1),
          Text(
            'Collapsed Directories (not recursed during scan, only total size recorded):',
            style: TextStyle(color: Colors.gray),
          ),
          SizedBox(height: 1),
          ...List.generate(items.length, (index) {
            final isSelected = index == _settingsIndex;
            final bgColor = isSelected ? Color.fromRGB(30, 50, 70) : null;
            return Container(
              decoration: bgColor != null
                  ? BoxDecoration(color: bgColor)
                  : null,
              child: Text(
                '  ${isSelected ? '\u{25b6}' : ' '} ${items[index]}',
                style: TextStyle(
                  color: isSelected ? Colors.cyan : Colors.white,
                  fontWeight: isSelected ? FontWeight.bold : null,
                ),
              ),
            );
          }),
          if (items.isEmpty)
            Text('  (none)', style: TextStyle(color: Colors.brightBlack)),
          if (_isAddingCollapsedDir)
            Row(
              children: [
                Text('  Add: ', style: TextStyle(color: Colors.gray)),
                Expanded(
                  child: TextField(
                    controller: _collapsedDirController,
                    focused: true,
                    placeholder: 'folder name',
                    placeholderStyle: TextStyle(color: Colors.brightBlack),
                    style: TextStyle(color: Colors.white),
                    maxLines: 1,
                    onSubmitted: _submitCollapsedDir,
                    onKeyEvent: (event) {
                      if (event.logicalKey == LogicalKey.escape) {
                        _cancelAddingCollapsedDir();
                        return true;
                      }
                      return false;
                    },
                  ),
                ),
              ],
            ),
          if (_settingsStatusMessage != null)
            Text(
              '  $_settingsStatusMessage',
              style: TextStyle(color: Colors.yellow),
            ),
          SizedBox(height: 1),
          Text(
            _isAddingCollapsedDir
                ? 'Type folder name  Enter Save  Esc Cancel'
                : '\u{2191}\u{2193} Select  a Add  d Remove  Esc/,/q Close',
            style: TextStyle(color: Colors.gray),
          ),
        ],
      ),
    );
  }

  Component _buildFooter() {
    final totalCount = _entries.length;
    final scannedCount = totalCount - _unscannedPaths.length;
    final scannedSize = _entries.fold<int>(0, (sum, e) => sum + e.size);

    return Padding(
      padding: EdgeInsets.symmetric(horizontal: 1),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(
            child: Text(
              _showTreemap
                  ? '\u{2191}\u{2193}\u{2190}\u{2192} Move  \u{23ce} Open  s Scan  o Finder  r Reload  \u{232b} Back  t/Esc Close'
                  : '\u{2191}\u{2193} Nav  \u{2192}/\u{23ce} Open  \u{2190}/\u{232b} Back  s Scan  a All  o Finder  t Treemap  , Settings  q Quit',
              style: TextStyle(color: Colors.gray),
              overflow: TextOverflow.ellipsis,
              maxLines: 1,
            ),
          ),
          Text(
            ' $scannedCount/$totalCount scanned  ${SizeFormatter.format(scannedSize)}',
            style: TextStyle(color: Colors.gray),
          ),
        ],
      ),
    );
  }
}
