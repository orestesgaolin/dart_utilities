import 'dart:io';

/// Space used on the disk behind a scanned volume.
///
/// Compared with the size of the scanned files, this shows how much space is
/// taken by things a directory walk cannot see: folders that need more
/// permissions, snapshots that keep deleted files, deleted files that are
/// still open, and file system metadata.
class VolumeUsage {
  /// Bytes used on the volumes the scan covers.
  final int used;

  /// Bytes used by volumes that share the same disk space, by name: on macOS
  /// swap space, the recovery system and others.
  final Map<String, int> otherVolumes;

  /// Local snapshots, which keep the content of deleted files on the disk.
  final int snapshots;

  VolumeUsage({
    required this.used,
    this.otherVolumes = const {},
    this.snapshots = 0,
  });

  int get otherVolumesUsed =>
      otherVolumes.values.fold(0, (sum, used) => sum + used);

  static const _macosDataVolume = '/System/Volumes/Data';

  /// The usage of the volume mounted at [path], or null if no volume is
  /// mounted there: usage is only known for a volume as a whole.
  static Future<VolumeUsage?> ofRoot(String path) async {
    final mounts = await _Mount.readAll();
    final root = mounts.where((mount) => mount.path == path).firstOrNull;
    // Container file systems report the usage of the host.
    if (root == null || !root.device.startsWith('/dev/')) return null;
    if (!Platform.isMacOS) return VolumeUsage(used: root.used);

    var used = root.used;
    final others = <String, int>{};
    if (path == '/') {
      // The Data volume is merged into the tree at / through firmlinks.
      var known = 0;
      for (final mount in mounts) {
        if (mount.container != root.container) continue;
        known += mount.used;
        if (mount == root) continue;
        if (mount.path == _macosDataVolume) {
          used += mount.used;
        } else {
          others[mount.path.split('/').last] = mount.used;
        }
      }
      final unknown = root.total - root.available - known;
      if (unknown > 0) others['not mounted'] = unknown;
    }
    return VolumeUsage(
      used: used,
      otherVolumes: others,
      snapshots: await _countSnapshots(path),
    );
  }

  /// The mount point that [path] is on.
  static Future<String> mountPointOf(String path) async {
    var best = '/';
    for (final mount in await _Mount.readAll()) {
      final isBelow =
          path == mount.path || path.startsWith('${mount.path}/');
      if (isBelow && mount.path.length > best.length) best = mount.path;
    }
    return best;
  }

  static Future<int> _countSnapshots(String path) async {
    try {
      final result = await Process.run('tmutil', ['listlocalsnapshots', path]);
      return RegExp(
        r'^com\.apple\.',
        multiLine: true,
      ).allMatches(result.stdout as String).length;
    } on ProcessException {
      return 0;
    }
  }
}

class _Mount {
  final String device;
  final String path;
  final int total;
  final int used;
  final int available;

  _Mount(this.device, this.path, this.total, this.used, this.available);

  /// The APFS container: volumes of one container share its free space.
  String? get container =>
      RegExp(r'^/dev/(disk\d+)s').firstMatch(device)?.group(1);

  static final _line = RegExp(
    r'^(.+?)\s+(\d+)\s+(\d+)\s+(\d+)\s+(?:\d+%|-)\s+(/.*)$',
    multiLine: true,
  );

  static Future<List<_Mount>> readAll() async {
    // Only local volumes, because an unreachable server would block df.
    final arguments = ['-P', '-k', '-l', if (Platform.isMacOS) '-n'];
    final ProcessResult result;
    try {
      result = await Process.run('df', arguments);
    } on ProcessException {
      return const [];
    }
    return [
      for (final match in _line.allMatches(result.stdout as String))
        _Mount(
          match[1]!,
          match[5]!,
          int.parse(match[2]!) * 1024,
          int.parse(match[3]!) * 1024,
          int.parse(match[4]!) * 1024,
        ),
    ];
  }
}
