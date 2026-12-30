import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'directory_lister.dart';

/// Lists directories with `readdir(3)` and `statx(2)`.
///
/// `struct statx` has the same layout on every architecture, unlike
/// `struct stat`, which differs between x86_64 and arm64.
class LinuxDirectoryLister implements DirectoryLister {
  static const _nameCapacity = 256; // NAME_MAX + 1

  // struct dirent
  static const _direntTypeOffset = 18;
  static const _direntNameOffset = 19;
  static const _typeDirectory = 4;
  static const _typeLink = 10;
  static const _typeRegular = 8;

  // <linux/stat.h>
  static const _atSymlinkNoFollow = 0x100;
  static const _atNoAutomount = 0x800;
  static const _basicStats = 0x7ff;
  static const _modeMask = 0xF000;

  static final _libc = DynamicLibrary.process();
  static final _opendir = _libc
      .lookupFunction<
        Pointer<Void> Function(Pointer<Utf8>),
        Pointer<Void> Function(Pointer<Utf8>)
      >('opendir');
  static final _readdir = _libc
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Void>),
        Pointer<Uint8> Function(Pointer<Void>)
      >('readdir');
  static final _closedir = _libc
      .lookupFunction<
        Int32 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('closedir');
  static final _dirfd = _libc
      .lookupFunction<
        Int32 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('dirfd');
  static final _statx = _libc
      .lookupFunction<
        Int32 Function(Int32, Pointer<Uint8>, Int32, Uint32, Pointer<Void>),
        int Function(int, Pointer<Uint8>, int, int, Pointer<Void>)
      >('statx');

  /// Every mount point, including bind mounts, which report the same device
  /// as their source and would otherwise be counted twice.
  static final Set<String> _mountPoints = _readMountPoints();

  final Pointer<Uint8> _stat = malloc<Uint8>(256);
  late final ByteData _statData = ByteData.sublistView(_stat.asTypedList(256));
  final _entry = RawEntry()..nameBytes = Uint8List(_nameCapacity);

  @override
  bool list(String path, void Function(RawEntry entry) onEntry) {
    final pathPointer = path.toNativeUtf8(allocator: malloc);
    final dir = _opendir(pathPointer);
    malloc.free(pathPointer);
    if (dir == nullptr) return false;
    try {
      final fd = _dirfd(dir);
      while (true) {
        final dirent = _readdir(dir);
        if (dirent == nullptr) return true;
        if (_parse(path, fd, dirent)) onEntry(_entry);
      }
    } finally {
      _closedir(dir);
    }
  }

  bool _parse(String parent, int fd, Pointer<Uint8> dirent) {
    final name = dirent + _direntNameOffset;
    var length = 0;
    while (name[length] != 0) {
      _entry.nameBytes[length] = name[length];
      length++;
    }
    final isSelf = length == 1 && name[0] == 0x2e;
    if (length == 2 && name[0] == 0x2e && name[1] == 0x2e) return false;

    _entry
      ..nameLength = length
      ..allocatedSize = 0
      ..shareId = 0
      ..isMountPoint = false;

    var type = dirent[_direntTypeOffset];
    // Everything but folders, which are measured when they are listed.
    if (isSelf || type != _typeDirectory) {
      final failed = _statx(
        fd,
        name,
        _atSymlinkNoFollow | _atNoAutomount,
        _basicStats,
        _stat.cast(),
      );
      if (failed != 0) return false;
      type = (_statData.getUint16(28, Endian.host) & _modeMask) >> 12;
      _entry.allocatedSize = _statData.getUint64(48, Endian.host) * 512;
    }

    if (isSelf) {
      _entry.kind = EntryKind.self;
    } else if (type == _typeDirectory) {
      _entry
        ..kind = EntryKind.directory
        ..allocatedSize = 0
        ..isMountPoint = _mountPoints.contains(
          parent == '/' ? '/${_entry.name}' : '$parent/${_entry.name}',
        );
    } else if (type == _typeRegular) {
      _entry.kind = EntryKind.file;
      if (_statData.getUint32(16, Endian.host) > 1) {
        _entry
          ..shareId = RawEntry.hardLinkId(_statData.getUint64(32, Endian.host))
          ..device =
              _statData.getUint32(136, Endian.host) << 32 |
              _statData.getUint32(140, Endian.host);
      }
    } else {
      _entry.kind = type == _typeLink ? EntryKind.link : EntryKind.other;
    }
    return true;
  }

  static Set<String> _readMountPoints() {
    try {
      return {
        for (final line in File('/proc/self/mountinfo').readAsLinesSync())
          line
              .split(' ')[4]
              .replaceAllMapped(
                RegExp(r'\\([0-7]{3})'),
                (m) => String.fromCharCode(int.parse(m[1]!, radix: 8)),
              ),
      };
    } on FileSystemException {
      return const {};
    }
  }

  @override
  void dispose() => malloc.free(_stat);
}
