import 'package:path/path.dart' as p;

import '../models/remote_entry.dart';

/// Parses numeric, full-ISO `ls -lan` output from the root provider.
List<RemoteEntry> parseRootDirectoryListing(String output, String directory) {
  final row = RegExp(
    r'^(\S+)\s+\d+\s+\S+\s+\S+\s+(\d+)\s+\S+\s+\S+\s+[+-]\d{2}:?\d{2} (.*)$',
  );
  final entries = <RemoteEntry>[];
  for (final line in output.split('\n')) {
    final match = row.firstMatch(line.replaceFirst(RegExp(r'\r$'), ''));
    if (match == null) continue;
    final permissions = match.group(1)!;
    final kind = switch (permissions[0]) {
      'd' => EntryKind.directory,
      'l' => EntryKind.symlink,
      _ => EntryKind.file,
    };
    var name = match.group(3)!;
    if (kind == EntryKind.symlink) {
      final arrow = name.lastIndexOf(' -> ');
      if (arrow >= 0) name = name.substring(0, arrow);
    }
    if (name == '.' || name == '..' || name.isEmpty) continue;
    entries.add(
      RemoteEntry(
        name: name,
        path: p.posix.join(directory, name),
        kind: kind,
        sizeBytes: kind == EntryKind.file
            ? int.tryParse(match.group(2)!) ?? 0
            : 0,
        permissions: permissions,
      ),
    );
  }
  return entries;
}
