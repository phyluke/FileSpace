import 'package:flutter/material.dart';

import '../models/remote_entry.dart';

/// File action menu styled after the supplied FileSpace HTML context menu.
class ContextMenuSheet extends StatelessWidget {
  const ContextMenuSheet({
    super.key,
    required this.entry,
    required this.protocol,
    required this.sizeLabel,
    required this.onSelected,
    this.canPaste = false,
    this.icon,
  });

  final RemoteEntry entry;
  final String protocol;
  final String sizeLabel;
  final ValueChanged<String> onSelected;
  final bool canPaste;
  final Widget? icon;

  PopupMenuItem<String> _item(
    String value,
    String emoji,
    String label, {
    bool enabled = true,
    Color? color,
    bool bold = false,
  }) => PopupMenuItem<String>(
    value: value,
    enabled: enabled,
    height: 42,
    padding: const EdgeInsets.symmetric(horizontal: 12),
    child: Row(
      children: [
        SizedBox(
          width: 25,
          child: Text(emoji, style: const TextStyle(fontSize: 18)),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            label,
            style: TextStyle(
              fontSize: 14,
              fontWeight: bold ? FontWeight.w700 : FontWeight.w500,
              color: color,
            ),
          ),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final width = (MediaQuery.sizeOf(context).width - 20)
        .clamp(0.0, 236.0)
        .toDouble();
    final metadata = entry.isDirectory ? 'Folder' : sizeLabel;
    return PopupMenuButton<String>(
      tooltip: 'File options',
      icon:
          icon ??
          const Icon(Icons.more_vert, size: 20, color: Color(0xFF94A3B8)),
      color: const Color(0xFF1F2633),
      elevation: 16,
      menuPadding: const EdgeInsets.symmetric(vertical: 4),
      constraints: BoxConstraints(
        minWidth: width,
        maxWidth: width,
        maxHeight: MediaQuery.sizeOf(context).height - 20,
      ),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: const BorderSide(color: Color(0xFF3D485E)),
      ),
      onSelected: onSelected,
      itemBuilder: (context) => [
        PopupMenuItem<String>(
          enabled: false,
          height: 58,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                entry.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                '$protocol • $metadata',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Color(0xFF94A3B8),
                  fontSize: 10,
                  fontFamily: 'monospace',
                ),
              ),
            ],
          ),
        ),
        const PopupMenuDivider(height: 1),
        _item('copy', '📋', 'Copy'),
        _item('move', '✂️', 'Move'),
        _item('paste', '📌', 'Paste', enabled: canPaste),
        const PopupMenuDivider(height: 8),
        _item('compress', '🗜️', 'Compress (.zip)'),
        if (entry.name.toLowerCase().endsWith('.zip'))
          _item('extract', '📦', 'Extract to folder'),
        _item('export', '📥', 'Export'),
        _item('share', '🔗', 'Share'),
        const PopupMenuDivider(height: 8),
        _item('rename', '✏️', 'Rename'),
        _item('delete', '🗑️', 'Delete', color: const Color(0xFFFCA5A5)),
        const PopupMenuDivider(height: 8),
        _item(
          'info',
          'ℹ️',
          'Info (Properties)',
          color: const Color(0xFF67E8F9),
          bold: true,
        ),
      ],
    );
  }
}
