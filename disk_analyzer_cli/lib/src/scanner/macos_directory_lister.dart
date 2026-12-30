import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'directory_lister.dart';

/// Lists directories with `getattrlistbulk(2)`.
///
/// One system call returns names, types and allocated sizes for hundreds of
/// entries, where `readdir` needs an extra `fstatat` for every single one.
class MacosDirectoryLister implements DirectoryLister {
  static const _bufferSize = 256 * 1024;

  // <fcntl.h>
  static const _openFlags =
      0x00000100 | // O_NOFOLLOW
      0x00100000 | // O_DIRECTORY
      0x01000000; //  O_CLOEXEC

  // <sys/attr.h>
  static const _cmnName = 0x00000001;
  static const _cmnDevId = 0x00000002;
  static const _cmnObjType = 0x00000008;
  static const _cmnFlags = 0x00040000;
  static const _cmnFileId = 0x02000000;
  static const _cmnError = 0x20000000;
  static const _cmnReturnedAttrs = 0x80000000;
  static const _dirMountStatus = 0x00000004;
  static const _fileLinkCount = 0x00000001;
  static const _fileAllocSize = 0x00000004;
  static const _extCloneId = 0x00000100;
  static const _extFlags = 0x00000200;
  static const _extCloneRefCount = 0x00001000;
  static const _optNoFollow = 0x00000001;
  static const _optExtendedAttrs = 0x00000020;

  // <sys/vnode.h> and <sys/stat.h>
  static const _typeRegular = 1;
  static const _typeDirectory = 2;
  static const _typeLink = 5;
  static const _flagDataless = 0x40000000;
  static const _mayShareBlocks = 0x00000001;
  static const _sharesAllBlocks = 0x00000040;

  /// Folders in `/` that lead to all files on the disk under another path.
  static const _rootMirrors = {'.nofollow', '.resolve', '.vol'};

  static final _libc = DynamicLibrary.process();
  static final _open = _libc
      .lookupFunction<
        Int32 Function(Pointer<Utf8>, Int32),
        int Function(Pointer<Utf8>, int)
      >('open');
  static final _close = _libc
      .lookupFunction<Int32 Function(Int32), int Function(int)>('close');
  static final _getattrlistbulk = _libc
      .lookupFunction<
        Int32 Function(Int32, Pointer<Void>, Pointer<Void>, Size, Uint64),
        int Function(int, Pointer<Void>, Pointer<Void>, int, int)
      >('getattrlistbulk');

  final Pointer<Uint32> _attrs = calloc<Uint32>(6);
  final Pointer<Uint8> _buffer = malloc<Uint8>(_bufferSize);
  late final Uint8List _bytes = _buffer.asTypedList(_bufferSize);
  late final ByteData _data = ByteData.sublistView(_bytes);
  final _entry = RawEntry();

  /// Clone attributes need macOS 13; older systems reject the whole request.
  late final bool _supportsClones;

  MacosDirectoryLister() {
    _entry.nameBytes = _bytes;
    _requestAttributes(clones: true);
    _supportsClones = _read('/', (_) {});
    if (!_supportsClones) _requestAttributes(clones: false);
  }

  void _requestAttributes({required bool clones}) {
    _attrs[0] = 5; // ATTR_BIT_MAP_COUNT
    _attrs[1] =
        _cmnReturnedAttrs |
        _cmnName |
        _cmnDevId |
        _cmnObjType |
        _cmnFlags |
        _cmnFileId |
        _cmnError;
    _attrs[3] = _dirMountStatus;
    _attrs[4] = _fileLinkCount | _fileAllocSize;
    _attrs[5] = clones ? _extCloneId | _extFlags | _extCloneRefCount : 0;
    _options = _optNoFollow | (clones ? _optExtendedAttrs : 0);
  }

  int _options = 0;

  @override
  bool list(String path, void Function(RawEntry entry) onEntry) =>
      _read(path, onEntry);

  bool _read(String path, void Function(RawEntry entry) onEntry) {
    final pathPointer = path.toNativeUtf8(allocator: malloc);
    final fd = _open(pathPointer, _openFlags);
    malloc.free(pathPointer);
    if (fd < 0) return false;
    try {
      while (true) {
        final count = _getattrlistbulk(
          fd,
          _attrs.cast(),
          _buffer.cast(),
          _bufferSize,
          _options,
        );
        if (count == 0) return true;
        if (count < 0) return false;
        var offset = 0;
        for (var i = 0; i < count; i++) {
          final length = _data.getUint32(offset, Endian.host);
          if (_parse(offset + 4)) {
            if (path == '/' && _rootMirrors.contains(_entry.name)) {
              _entry.isMountPoint = true;
            }
            onEntry(_entry);
          }
          offset += length;
        }
      }
    } finally {
      _close(fd);
    }
  }

  /// Decodes one entry. Attributes are packed in bit order, and only those
  /// flagged in the leading `attribute_set_t` are present.
  bool _parse(int start) {
    final data = _data;
    final common = data.getUint32(start, Endian.host);
    final dir = data.getUint32(start + 8, Endian.host);
    final file = data.getUint32(start + 12, Endian.host);
    final ext = data.getUint32(start + 16, Endian.host);
    var at = start + 20;

    // Set when the entry disappeared or failed while it was being listed.
    if (common & _cmnError != 0) {
      if (data.getUint32(at, Endian.host) != 0) return false;
      at += 4;
    }
    if (common & _cmnName == 0) return false;

    final entry = _entry;
    entry.nameStart = at + data.getInt32(at, Endian.host);
    entry.nameLength = data.getUint32(at + 4, Endian.host) - 1;
    at += 8;

    entry.device = 0;
    if (common & _cmnDevId != 0) {
      entry.device = data.getInt32(at, Endian.host);
      at += 4;
    }
    var type = 0;
    if (common & _cmnObjType != 0) {
      type = data.getUint32(at, Endian.host);
      at += 4;
    }
    var flags = 0;
    if (common & _cmnFlags != 0) {
      flags = data.getUint32(at, Endian.host);
      at += 4;
    }
    var inode = 0;
    if (common & _cmnFileId != 0) {
      inode = data.getUint64(at, Endian.host);
      at += 8;
    }

    entry
      ..allocatedSize = 0
      ..shareId = 0
      ..isMountPoint = false
      ..isCloudOnly = flags & _flagDataless != 0;

    if (type == _typeDirectory) {
      entry.kind = EntryKind.directory;
      if (dir & _dirMountStatus != 0) {
        entry.isMountPoint = data.getUint32(at, Endian.host) != 0;
      }
      return true;
    }
    entry.kind = switch (type) {
      _typeRegular => EntryKind.file,
      _typeLink => EntryKind.link,
      _ => EntryKind.other,
    };
    var links = 1;
    if (file & _fileLinkCount != 0) {
      links = data.getUint32(at, Endian.host);
      at += 4;
    }
    if (file & _fileAllocSize != 0) {
      entry.allocatedSize = data.getInt64(at, Endian.host);
      at += 8;
    }
    if (type != _typeRegular) return true;

    var clone = 0;
    if (ext & _extCloneId != 0) {
      clone = data.getUint64(at, Endian.host);
      at += 8;
    }
    if (ext & _extFlags != 0) {
      final extFlags = data.getUint64(at, Endian.host);
      at += 8;
      final references = ext & _extCloneRefCount != 0
          ? data.getUint32(at, Endian.host)
          : 0;
      final isClone =
          extFlags & _sharesAllBlocks != 0 ||
          extFlags & _mayShareBlocks != 0 && references > 1;
      if (!isClone) clone = 0;
    } else {
      clone = 0;
    }

    // Every hard link of a cloned file reports the same clone id, so the
    // clone id also covers files that are both.
    if (clone != 0) {
      entry.shareId = RawEntry.cloneId(clone);
    } else if (links > 1) {
      entry.shareId = RawEntry.hardLinkId(inode);
    }
    return true;
  }

  @override
  void dispose() {
    calloc.free(_attrs);
    malloc.free(_buffer);
  }
}
