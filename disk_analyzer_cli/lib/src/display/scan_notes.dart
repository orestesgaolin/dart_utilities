import '../storage/models.dart';
import 'size_formatter.dart';

/// Explains what the total of a scan leaves out, one line per topic.
///
/// The total only covers files that can be read, each counted once. These
/// notes account for the rest, so that the numbers add up to the used space
/// the system reports.
class ScanNotes {
  static List<String> describe(ScanRecord scan) {
    String size(int bytes) => SizeFormatter.format(bytes);
    final hidden = scan.hiddenSize;
    final folders = scan.unreadableDirs == 1 ? 'folder' : 'folders';
    return [
      if (scan.duplicateFiles > 0)
        'Duplicates:  ${size(scan.duplicateBytes)} in ${scan.duplicateFiles} '
            'hard links and clones, not counted again',
      if (hidden != null) ...[
        'Hidden:      ${size(hidden)} (${_hiddenCauses(scan, folders)})',
        'Volume:      ${size(scan.volumeUsed!)} used',
      ] else if (scan.unreadableDirs > 0)
        'Not counted: ${scan.unreadableDirs} $folders without read permission',
      if (scan.otherVolumes.isNotEmpty)
        'Other:       ${size(scan.otherVolumes.values.fold(0, (a, b) => a + b))}'
            ' on volumes sharing the disk (${_otherVolumes(scan)})',
    ];
  }

  /// A single line for places with little room.
  static String? summarize(ScanRecord scan) {
    final parts = [
      if (scan.hiddenSize case final hidden? when hidden > 0)
        '+ ${SizeFormatter.format(hidden)} hidden system data',
      if (scan.duplicateBytes > 0)
        '${SizeFormatter.format(scan.duplicateBytes)} of duplicates not counted',
      if (scan.unreadableDirs > 0) '${scan.unreadableDirs} unreadable folders',
    ];
    return parts.isEmpty ? null : parts.join('  \u{00b7}  ');
  }

  static String _hiddenCauses(ScanRecord scan, String folders) => [
    if (scan.unreadableDirs > 0) '${scan.unreadableDirs} unreadable $folders',
    if (scan.snapshots > 0)
      '${scan.snapshots} ${scan.snapshots == 1 ? 'snapshot' : 'snapshots'} '
          'keeping deleted files',
    'deleted files still open',
    'metadata',
  ].join(', ');

  static String _otherVolumes(ScanRecord scan) {
    final volumes = scan.otherVolumes.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return volumes
        .map((volume) => '${volume.key} ${SizeFormatter.format(volume.value)}')
        .join(', ');
  }
}
