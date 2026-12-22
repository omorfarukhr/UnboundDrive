import 'package:flutter/material.dart';
import '../../../../app/theme/app_colors.dart';
import '../../domain/models/drive_item.dart';
import '../controllers/drive_controller.dart';

/// Asks for a new name. The file extension is shown but cannot be changed,
/// because the app picks the preview by it.
class RenameDialog extends StatefulWidget {
  final DriveItem item;

  const RenameDialog({super.key, required this.item});

  static Future<String?> show(BuildContext context, DriveItem item) =>
      showDialog<String>(context: context, builder: (_) => RenameDialog(item: item));

  @override
  State<RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<RenameDialog> {
  late final String _suffix;
  late final TextEditingController _controller;
  String? _error;

  @override
  void initState() {
    super.initState();
    final name = widget.item.name;
    final dot = widget.item.isFolder ? -1 : name.lastIndexOf('.');
    _suffix = dot > 0 ? name.substring(dot) : "";
    final base = dot > 0 ? name.substring(0, dot) : name;
    _controller = TextEditingController(text: base)
      ..selection = TextSelection(baseOffset: 0, extentOffset: base.length);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final base = _controller.text.trim();
    final problem = DriveController.nameProblem(base);
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    Navigator.pop(context, "$base$_suffix");
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: AppColors.darkCard,
      title: Text(
        widget.item.isFolder ? "Rename folder" : "Rename file",
        style: const TextStyle(color: AppColors.textLight, fontWeight: FontWeight.bold),
      ),
      content: TextField(
        controller: _controller,
        autofocus: true,
        style: const TextStyle(color: AppColors.textLight),
        decoration: InputDecoration(suffixText: _suffix, errorText: _error),
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text("Cancel", style: TextStyle(color: AppColors.textMuted)),
        ),
        ElevatedButton(onPressed: _submit, child: const Text("Rename")),
      ],
    );
  }
}

/// The chosen place. A null [folderId] is the top level, which has to differ
/// from "nothing chosen".
class MoveTarget {
  final String? folderId;
  const MoveTarget(this.folderId);
}

class MoveDialog extends StatelessWidget {
  final DriveItem item;
  final List<DriveItem> folders;

  const MoveDialog({super.key, required this.item, required this.folders});

  static Future<MoveTarget?> show(BuildContext context, DriveItem item, List<DriveItem> folders) =>
      showDialog<MoveTarget>(
        context: context,
        builder: (_) => MoveDialog(item: item, folders: folders),
      );

  /// Folders in tree order with their depth. Folders whose parent is missing
  /// are listed at the top so they stay reachable.
  List<(DriveItem, int)> _tree() {
    final ids = {for (final f in folders) f.id};
    final result = <(DriveItem, int)>[];
    void add(String? parentId, int depth) {
      final children = folders
          .where((f) => parentId == null
              ? f.parentFolderId == null || !ids.contains(f.parentFolderId)
              : f.parentFolderId == parentId)
          .toList()
        ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
      for (final folder in children) {
        result.add((folder, depth));
        add(folder.id, depth + 1);
      }
    }

    add(null, 0);
    return result;
  }

  @override
  Widget build(BuildContext context) {
    Widget row(String name, IconData icon, String? folderId, int depth) {
      final isCurrent = item.parentFolderId == folderId;
      return ListTile(
        contentPadding: EdgeInsets.only(left: 8.0 + depth * 20, right: 8),
        leading: Icon(icon, color: AppColors.primaryLight),
        title: Text(name, style: const TextStyle(color: AppColors.textLight), overflow: TextOverflow.ellipsis),
        subtitle: isCurrent
            ? const Text("Current place", style: TextStyle(color: AppColors.textMuted, fontSize: 11))
            : null,
        enabled: !isCurrent,
        onTap: () => Navigator.pop(context, MoveTarget(folderId)),
      );
    }

    return AlertDialog(
      backgroundColor: AppColors.darkCard,
      title: Text(
        "Move '${item.name}' to",
        style: const TextStyle(color: AppColors.textLight, fontWeight: FontWeight.bold, fontSize: 17),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      content: SizedBox(
        width: 360,
        child: ListView(
          shrinkWrap: true,
          children: [
            row("All files", Icons.home_rounded, null, 0),
            for (final (folder, depth) in _tree()) row(folder.name, Icons.folder_rounded, folder.id, depth + 1),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text("Cancel", style: TextStyle(color: AppColors.textMuted)),
        ),
      ],
    );
  }
}
