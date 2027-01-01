import 'dart:io';

import '../display/size_formatter.dart';
import '../storage/database.dart';

/// Opens the cache and tells when that removed one of an older version.
DiskDatabase openCache({Duration busyTimeout = const Duration(seconds: 5)}) {
  final db = DiskDatabase.open(null, busyTimeout);
  if (db.discardedBytes > 0) {
    stdout.writeln(
      '  🧹 Removed the cache of an older version '
      '(${SizeFormatter.format(db.discardedBytes)}). '
      'Earlier scans have to be repeated.',
    );
  }
  return db;
}
