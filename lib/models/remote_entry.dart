enum EntryKind { file, directory, symlink }

class RemoteEntry {
  final String name;
  final String path;
  final EntryKind kind;
  final int sizeBytes;
  final DateTime? modified;
  final String? permissions;

  const RemoteEntry({
    required this.name,
    required this.path,
    required this.kind,
    this.sizeBytes = 0,
    this.modified,
    this.permissions,
  });

  bool get isDirectory => kind == EntryKind.directory;
}
