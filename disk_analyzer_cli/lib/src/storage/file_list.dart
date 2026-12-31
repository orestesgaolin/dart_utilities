import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// A file as stored in the packed list of its directory.
typedef PackedFile = ({String name, int size, bool isDuplicate});

/// Packs the files of one directory into a compact byte string.
///
/// Storing a row per file costs more for keys and record headers than for the
/// data itself. Packed, a file takes its name plus about three bytes, and
/// larger lists are deflated on top of that.
///
/// Layout per file: varint(blocks << 1 | isDuplicate), varint(name length),
/// name in UTF-8.
class FileListBuilder {
  static const blockSize = 512;

  /// Shorter lists do not shrink enough to pay for the deflate setup.
  static const _compressFrom = 128;

  static const _raw = 0;
  static const _deflated = 1;

  // Lists are small, so a small window compresses just as well and avoids
  // allocating the default 256 KB of state for every directory.
  static final _encoder = ZLibEncoder(
    raw: true,
    level: 6,
    windowBits: 12,
    memLevel: 5,
  );
  static final _decoder = ZLibDecoder(raw: true, windowBits: 12);

  Uint8List _bytes = Uint8List(4096);
  int _length = 0;

  void clear() => _length = 0;

  void add(
    Uint8List nameSource,
    int nameStart,
    int nameLength, {
    required int size,
    bool isDuplicate = false,
  }) {
    _reserve(nameLength + 20);
    _addVarint((size ~/ blockSize) << 1 | (isDuplicate ? 1 : 0));
    _addVarint(nameLength);
    _bytes.setRange(_length, _length + nameLength, nameSource, nameStart);
    _length += nameLength;
  }

  /// The uncompressed list, for lists that are still going to change.
  Uint8List takeUnpacked() => _bytes.sublist(0, _length);

  /// The list as stored in the database, or null when there are no files.
  Uint8List? takePacked() {
    if (_length == 0) return null;
    final content = Uint8List.sublistView(_bytes, 0, _length);
    if (_length >= _compressFrom) {
      final deflated = _encoder.convert(content);
      if (deflated.length < _length) return _tagged(_deflated, deflated);
    }
    return _tagged(_raw, content);
  }

  static Uint8List _tagged(int tag, List<int> content) =>
      Uint8List(content.length + 1)
        ..[0] = tag
        ..setRange(1, content.length + 1, content);

  void _addVarint(int value) {
    while (value > 0x7f) {
      _bytes[_length++] = value & 0x7f | 0x80;
      value >>= 7;
    }
    _bytes[_length++] = value;
  }

  void _reserve(int extra) {
    if (_length + extra <= _bytes.length) return;
    _bytes = Uint8List((_length + extra) * 2)..setRange(0, _length, _bytes);
  }

  static Uint8List? pack(Iterable<PackedFile> files) {
    final builder = FileListBuilder();
    for (final file in files) {
      final name = utf8.encode(file.name);
      builder.add(
        name,
        0,
        name.length,
        size: file.size,
        isDuplicate: file.isDuplicate,
      );
    }
    return builder.takePacked();
  }

  static List<PackedFile> unpack(Uint8List? packed) {
    if (packed == null || packed.isEmpty) return const [];
    var content = Uint8List.sublistView(packed, 1);
    if (packed[0] == _deflated) {
      content = Uint8List.fromList(_decoder.convert(content));
    }
    final files = <PackedFile>[];
    visit(content, (index, start, length, size, isDuplicate) {
      files.add((
        name: utf8.decode(
          Uint8List.sublistView(content, start, start + length),
          allowMalformed: true,
        ),
        size: size,
        isDuplicate: isDuplicate,
      ));
    });
    return files;
  }

  /// Walks over an uncompressed list without decoding the names.
  static void visit(
    Uint8List content,
    void Function(
      int index,
      int nameStart,
      int nameLength,
      int size,
      bool isDuplicate,
    )
    onFile,
  ) {
    var at = 0;
    int readVarint() {
      var value = 0;
      for (var shift = 0; ; shift += 7) {
        final byte = content[at++];
        value |= (byte & 0x7f) << shift;
        if (byte < 0x80) return value;
      }
    }

    for (var index = 0; at < content.length; index++) {
      final head = readVarint();
      final length = readVarint();
      onFile(index, at, length, (head >> 1) * blockSize, head & 1 != 0);
      at += length;
    }
  }
}
