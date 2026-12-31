import 'dart:io';

import 'package:path/path.dart' as p;

/// Like `p.join`, without parsing [parent] for every entry of a scan.
String joinPath(String parent, String name) =>
    parent == '/' ? '/$name' : '$parent/$name';

/// Whether [path] is [directory] itself or something below it.
bool isWithin(String directory, String path) =>
    path == directory || path.startsWith(joinPath(directory, ''));

/// The names that lead from [directory] down to [path].
List<String> namesBelow(String directory, String path) =>
    path == directory ? const [] : p.split(p.relative(path, from: directory));

/// Where the cache and the configuration are stored.
String get dataDirectory {
  final home =
      Platform.environment['HOME'] ??
      Platform.environment['USERPROFILE'] ??
      '.';
  return p.join(home, '.disk_cleaner');
}
