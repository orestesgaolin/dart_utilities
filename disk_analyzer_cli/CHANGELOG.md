## 2.0.0

**Performance**

- scan 4 to 6 times faster: folders are read in parallel, and on macOS with bulk system calls (`getattrlistbulk`). A whole disk with 7 million entries went from 160 to 27 seconds.
- shrink the cache to about a thirtieth, from 3.5 GB to 115 MB for the same disk: one row per folder with a packed list of its files, instead of several copies of the full path per file.
- remove older scans that a new scan covers.
- scan several folders in the TUI without a pause of two seconds after each.
- scans need more memory than before: about 850 MB instead of 125 MB for the same disk.

**Bug Fixes**

- count APFS clones once.
- count hard links once in collapsed folders such as `node_modules` and `.git`, and when a subfolder is scanned again.
- update the sizes of all folders above when the TUI finds new, changed or deleted files.
- don't offer symbolic links to folders for scanning in the TUI, and don't add the size of their targets.
- `delete` removes a symbolic link instead of reporting the size of its target, and updates the cache.
- sizes stay complete with `--max-depth`: deeper folders are counted, but not stored.
- find scans of folders whose path contains a symbolic link, such as `/tmp` on macOS.
- fix file types on Linux on ARM.

**Features**

- show the hidden space of a whole volume: protected folders, snapshots, deleted files that are still open, and other volumes on the same disk.
- mark duplicates and folders without read permission.
- save partial results on Ctrl+C.
- add `scan --jobs`.
- support nocterm 0.9.0.

**Breaking Changes**

- caches of earlier versions are removed and their disk space is freed. Scan again to rebuild them.
- remove `scan --batch-size`.
- the library no longer exports the scan worker, `ScanRecord.status` is now `isPartial`, and members that nothing used are removed.
- `DiskScanner.scan` returns a `ScanTree` instead of streaming entries, and `DiskDatabase` stores it with `saveScan` and `replaceSubtree`.

## 1.1.2

- fix treemap viewer

## 1.1.1

Features

- add treemap viewer
- disk_analyzer_cli: treemap shortcuts + rescan size tests
- disk_analyzer_cli: left/right arrow navigation in list view


## 1.1.0

**Performance**

- add native `readdir()`/`fstatat()` traversal on macOS and Linux for much faster scans.
- reuse native stat/path buffers during scans to reduce allocation overhead.
- add scan benchmarks with ncdu comparisons and real-directory targets.

**Features**

- add `scan --batch-size` for tuning SQLite write batches.
- edit ignored folders in tui

## 1.0.1

**Bug Fixes**

- enhance index creation for entries to improve query performance

## 1.0.0

- Initial version of the project.
