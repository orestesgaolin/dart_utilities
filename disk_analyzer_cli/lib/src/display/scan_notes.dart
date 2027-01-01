import '../scanner/volume_usage.dart';
import '../storage/models.dart';
import 'size_formatter.dart';

/// Explains what the total of a scan leaves out, one line per topic.
///
/// The total only covers files that can be read, each counted once. These
/// notes account for the rest, so that the numbers add up to the used space
/// the system reports.
class ScanNotes {
  static List<String> describe(ScanRecord scan) {
    final volume = scan.volume;
    return [
      if (scan.duplicateFiles > 0)
        'Duplicates:  ${_size(scan.duplicateBytes)} in ${scan.duplicateFiles} '
            'hard links and clones, not counted again',
      if (volume != null) ...[
        'Hidden:      ${_size(scan.hiddenSize!)} (${_hiddenCauses(scan)})',
        'Volume:      ${_size(volume.used)} used',
      ] else if (scan.unreadableDirs > 0)
        'Not counted: ${_count(scan.unreadableDirs, 'folder')} without read '
            'permission',
      if (volume != null && volume.otherVolumes.isNotEmpty)
        'Other:       ${_size(volume.otherVolumesUsed)} on volumes sharing the '
            'disk (${_otherVolumes(volume)})',
    ];
  }

  /// A single line for places with little room.
  static String? summarize(ScanRecord scan) {
    final parts = [
      if (scan.hiddenSize case final hidden? when hidden > 0)
        '+ ${_size(hidden)} hidden system data',
      if (scan.duplicateBytes > 0)
        '${_size(scan.duplicateBytes)} of duplicates not counted',
      if (scan.unreadableDirs > 0)
        _count(scan.unreadableDirs, 'unreadable folder'),
    ];
    return parts.isEmpty ? null : parts.join('  \u{00b7}  ');
  }

  static String _hiddenCauses(ScanRecord scan) {
    final snapshots = scan.volume!.snapshots;
    return [
      if (scan.unreadableDirs > 0)
        _count(scan.unreadableDirs, 'unreadable folder'),
      if (snapshots > 0)
        '${_count(snapshots, 'snapshot')} keeping deleted files',
      'deleted files still open',
      'metadata',
    ].join(', ');
  }

  static String _otherVolumes(VolumeUsage volume) {
    final volumes = volume.otherVolumes.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return volumes
        .map((volume) => '${volume.key} ${_size(volume.value)}')
        .join(', ');
  }

  static String _size(int bytes) => SizeFormatter.format(bytes);

  static String _count(int count, String noun) =>
      '$count $noun${count == 1 ? '' : 's'}';
}
