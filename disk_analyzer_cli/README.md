# Disk Analyzer CLI

A Dart CLI tool to analyze disk space usage.

## Features

- **Fast scans** — reads folders in parallel with bulk system calls: a whole disk with 7 million entries in under 30 seconds
- **Small cache** — results are kept in SQLite with about 16 bytes per file, so the same disk takes about 110 MB
- **Interactive TUI** — navigate your filesystem with a terminal UI, see sizes and percentages at a glance
- **Real sizes** — reports allocated space instead of file lengths, and counts data that has several names (hard links, APFS clones) only once
- **Hidden space** — a scan of a whole volume shows how much is used by things no folder contains: snapshots, protected folders, swap
- **Delete** files/folders with size preview, confirmation, and dry-run mode

## Installation

```bash
dart pub global activate disk_analyzer_cli
```

Or run directly:

```bash
dart run bin/disk_analyzer_cli.dart <command>
```

## Command

### `scan` — Scan a directory

```bash
# Scan current directory
disk_analyzer_cli scan

# Scan a specific path
disk_analyzer_cli scan /Users/dominik

# Store details only 4 levels deep (sizes still include everything below)
disk_analyzer_cli scan /Users/dominik --max-depth 4

# Stop after 5 minutes and keep what was found (Ctrl+C does the same)
disk_analyzer_cli scan /Users/dominik --timeout 5m

# Scan the whole disk, including an estimate of hidden system data
disk_analyzer_cli scan /

# Read only 2 folders at a time, to leave more of the computer for other work
disk_analyzer_cli scan / --jobs 2
```

#### What is counted

| | |
| --- | --- |
| Hidden files | Always included. |
| Hard links, APFS clones | Counted once, for the first path in alphabetical order. Other names show up as duplicates with a size of 0. When the counted one is deleted, open or scan the folder of another name to count that instead. |
| Symbolic links | Not followed. With `--follow-links`, links to folders outside of the scanned one are. |
| Sparse and compressed files | Counted with the space they take, not with their length. |
| Files that are only in the cloud | Take no space and are not downloaded. |
| Other mounted volumes | Left out. Scan them separately. |
| `node_modules`, `.git` | Counted, but their content is not listed until you scan them. See `--ignore-dirs`. |
| Folders without read permission | Reported. Their size is part of the hidden space when you scan a whole volume. |

For a whole volume, the summary compares the files that were found with the
space the file system reports as used:

```
  Total size:  579.6 GB
  Duplicates:  249.9 GB in 666042 hard links and clones, not counted again
  Hidden:      204.4 GB (841 unreadable folders, 1 snapshot keeping deleted files, deleted files still open, metadata)
  Volume:      783.9 GB used
  Other:       77.9 GB on volumes sharing the disk (Build 48.2 GB, VM 18.0 GB, Preboot 9.5 GB)
```

To see more of the hidden space, give your terminal Full Disk Access or run the
scan with `sudo`.

On Linux, copy-on-write copies (reflinks) are not recognized as duplicates. On
systems other than macOS and Linux, sizes are file lengths, and neither
duplicates nor hidden space are reported.

### `show` — Display cached scan data

```bash
# Show top-level usage
disk_analyzer_cli show /Users/dominik

# Show 3 levels deep, top 10 per level
disk_analyzer_cli show /Users/dominik --depth 3 --top 10

# Sort by name, directories only
disk_analyzer_cli show /Users/dominik --sort name --dirs-only

# Filter by minimum size
disk_analyzer_cli show /Users/dominik --min-size 1GB
```

### `tui` — Interactive terminal UI

![](https://github.com/orestesgaolin/dart_utilities/blob/main/disk_analyzer_cli/doc/screenshot_tui.png?raw=true)

```bash
# Launch TUI for a scanned path
disk_analyzer_cli tui /Users/dominik
```

**Keyboard shortcuts:**

| Key                 | Action                                |
| ------------------- | ------------------------------------- |
| `↑` `↓`             | Navigate entries                      |
| `Enter` / `→`       | Open folder                           |
| `Backspace` / `Esc` / `←` | Go back (restores previous selection) |
| `s`                 | Scan selected folder (background)     |
| `a`                 | Scan all unscanned folders            |
| `o`                 | Open in Finder                        |
| `r`                 | Reload current view                   |
| `t`                 | Toggle treemap view                   |
| `PgUp` / `PgDn`     | Page navigation                       |
| `Home` / `End`      | Jump to first/last                    |
| `q`                 | Quit                                  |

In the treemap view (`t`), arrow keys move the highlight, `Enter` drills into a
folder, and `s` / `o` / `r` scan, open in Finder, or reload the highlighted tile.

The TUI automatically discovers folders on disk that aren't in the cache (shown with `📂⚡`). When you open a folder, new, changed and deleted files are updated together with the sizes of all folders above. Duplicates are marked with 🔗 and folders without read permission with 🔒.

### `delete` — Delete files or folders

```bash
# Delete with confirmation and size preview
disk_analyzer_cli delete /path/to/large/folder

# Dry run — see what would be deleted
disk_analyzer_cli delete /path/to/folder --dry-run

# Skip confirmation
disk_analyzer_cli delete /path/to/folder --force
```

### `clean` — Manage cached scan data

```bash
# Interactive: choose which scans to remove
disk_analyzer_cli clean

# Remove all cached data
disk_analyzer_cli clean --all
```

## Architecture

```
lib/
├── src/
│   ├── commands/       # CLI commands (scan, show, delete, clean, tui)
│   ├── display/        # Tree renderer, size formatter, TUI app
│   ├── scanner/        # Native directory listing, parallel walk, volume usage
│   └── storage/        # SQLite database, packed file lists, models
└── disk_analyzer_cli.dart  # Barrel export
```

- **Scanner**: Several isolates read folders in parallel, with `getattrlistbulk()` on macOS and `readdir()`/`statx()` on Linux. A disk with 7 million entries needs about 850 MB of memory while it is scanned.
- **Storage**: SQLite with one row per folder. The names and sizes of its files are packed into a single compressed value.
- **TUI**: Built with [nocterm](https://pub.dev/packages/nocterm), Flutter-like stateful components. Scans run in a background isolate with its own database connection.

## Benchmarks

The `benchmark/` directory contains a reproducible scan benchmark harness that
compares scanner-only runs, scanner + SQLite runs, full CLI scans, and ncdu
scan/export modes when `ncdu` is installed.

```bash
dart run benchmark/scan_benchmark.dart --profiles smoke,mixed --iterations 5
```

See `benchmark/README.md` for fixture profiles, ncdu parity commands, and notes
on interpreting warm-cache results.

## Data Location

The scan cache is stored at `~/.disk_cleaner/cache.db`. It takes about 16 bytes per file or folder: 112 MB for a disk with 7 million entries. A new scan replaces the older scans it covers.

Version 2 cannot read caches of earlier versions. It deletes them the first time it runs, which frees their disk space, and you have to scan again.
