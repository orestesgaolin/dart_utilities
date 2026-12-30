import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'linux_directory_lister.dart';
import 'macos_directory_lister.dart';

enum EntryKind {
  /// The listed directory itself, reported so its own blocks can be counted.
  self,
  file,
  directory,

  /// Symbolic links. Only the space of the link itself is reported, which is
  /// often zero, never that of its target.
  link,
  other,
}

/// One directory entry as reported by a [DirectoryLister].
///
/// A lister reuses a single instance for every callback, so listing a folder
/// with 100k files allocates nothing per file. Copy whatever has to outlive
/// the callback.
class RawEntry {
  EntryKind kind = EntryKind.other;

  /// UTF-8 name: [nameLength] bytes of [nameBytes] starting at [nameStart].
  Uint8List nameBytes = Uint8List(0);
  int nameStart = 0;
  int nameLength = 0;

  /// Bytes allocated on disk (what `du` counts), not the logical length.
  /// Always a multiple of 512, the unit in which sizes are stored.
  int get allocatedSize => _allocatedSize;
  set allocatedSize(int bytes) => _allocatedSize = (bytes + 511) & ~511;
  int _allocatedSize = 0;

  /// Whatever is below does not belong to the listed folder: another file
  /// system is mounted here, or the system shows its root a second time.
  bool isMountPoint = false;

  /// The content lives in the cloud. Listing it would trigger a download.
  bool isCloudOnly = false;

  /// Identifies the data of a file that may be reachable through several
  /// names: hard links and APFS clones. Zero when the data has one name only.
  int shareId = 0;
  int device = 0;

  String get name => utf8.decode(
    Uint8List.sublistView(nameBytes, nameStart, nameStart + nameLength),
    allowMalformed: true,
  );

  void setName(String name) {
    nameBytes = utf8.encode(name);
    nameStart = 0;
    nameLength = nameBytes.length;
  }

  // Inode and clone numbers are separate namespaces, so keep them apart.
  static int hardLinkId(int inode) => inode << 1;
  static int cloneId(int id) => id << 1 | 1;
}

/// Lists the direct children of a directory together with their disk usage.
abstract class DirectoryLister {
  factory DirectoryLister() {
    if (Platform.isMacOS) return MacosDirectoryLister();
    if (Platform.isLinux) return LinuxDirectoryLister();
    return PortableDirectoryLister();
  }

  /// Calls [onEntry] for every child of [path].
  ///
  /// Returns false when the directory could not be read completely.
  bool list(String path, void Function(RawEntry entry) onEntry);

  void dispose();
}

/// Fallback for platforms without a native lister.
///
/// Only logical sizes are available, and hard links cannot be recognized.
class PortableDirectoryLister implements DirectoryLister {
  final _entry = RawEntry();

  @override
  bool list(String path, void Function(RawEntry entry) onEntry) {
    try {
      for (final entity in Directory(path).listSync(followLinks: false)) {
        final slash = entity.path.lastIndexOf(Platform.pathSeparator);
        _entry
          ..setName(entity.path.substring(slash + 1))
          ..allocatedSize = 0
          ..kind = switch (entity) {
            File() => EntryKind.file,
            Directory() => EntryKind.directory,
            Link() => EntryKind.link,
            _ => EntryKind.other,
          };
        if (entity is File) {
          final size = entity.statSync().size;
          _entry.allocatedSize = size < 0 ? 0 : size;
        }
        onEntry(_entry);
      }
      return true;
    } on FileSystemException {
      return false;
    }
  }

  @override
  void dispose() {}
}
