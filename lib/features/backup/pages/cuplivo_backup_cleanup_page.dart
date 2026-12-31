import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/providers/cuplivo_incremental_backup_provider.dart';
import '../../../core/services/backup/cuplivo_incremental_backup_logic.dart';
import '../../../icons/lucide_adapter.dart';

/// Lists all existing WebDAV/S3 backups newest-first with date, size, and type
/// badges, allowing multi-select deletion while strictly refusing to delete
/// both the newest backup and the original/OG (first) full backup.
class CuplivoBackupCleanupPage extends StatefulWidget {
  const CuplivoBackupCleanupPage({super.key, this.initialDestination});

  final CuplivoBackupDestination? initialDestination;

  @override
  State<CuplivoBackupCleanupPage> createState() =>
      _CuplivoBackupCleanupPageState();
}

class _CuplivoBackupCleanupPageState extends State<CuplivoBackupCleanupPage> {
  CuplivoBackupDestination? _destination;
  List<CuplivoManagedBackupItem> _items = const [];
  final Set<String> _selectedIds = <String>{};
  bool _loading = true;
  bool _deleting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final provider = context.read<CuplivoIncrementalBackupProvider>();
    final configured = provider.configuredDestinations;
    if (widget.initialDestination != null &&
        configured.contains(widget.initialDestination)) {
      _destination = widget.initialDestination;
    } else if (configured.isNotEmpty) {
      _destination = configured.first;
    }
    _refresh();
  }

  Future<void> _refresh() async {
    final dest = _destination;
    if (dest == null) {
      setState(() {
        _loading = false;
        _items = const [];
        _selectedIds.clear();
        _error = 'No WebDAV or S3 backup destination is configured.';
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
      _selectedIds.clear();
    });
    try {
      final list = await context
          .read<CuplivoIncrementalBackupProvider>()
          .listRemoteBackups(dest);
      if (!mounted) return;
      setState(() {
        _items = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  Future<void> _deleteSelected() async {
    final dest = _destination;
    if (dest == null || _selectedIds.isEmpty || _deleting) return;

    final selectedItems = _items
        .where((i) => _selectedIds.contains(i.entry.id))
        .toList();
    if (selectedItems.any((i) => i.isProtected)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Cannot delete the newest backup or the original (OG) full backup.',
          ),
        ),
      );
      return;
    }

    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete selected backups?'),
        content: Text(
          'Permanently delete ${_selectedIds.length} backup(s) from ${dest == CuplivoBackupDestination.webdav ? "WebDAV" : "S3"}?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;

    setState(() => _deleting = true);
    try {
      final result = await context
          .read<CuplivoIncrementalBackupProvider>()
          .deleteRemoteBackups(
            destination: dest,
            selectedIds: Set<String>.of(_selectedIds),
          );
      if (!mounted) return;
      final parts = <String>[];
      if (result.deletedCount > 0) {
        parts.add('Deleted ${result.deletedCount} backup(s).');
      }
      if (result.refusedProtectedCount > 0) {
        parts.add(
          'Refused to delete ${result.refusedProtectedCount} protected backup(s) (newest / OG full).',
        );
      }
      if (parts.isNotEmpty) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(parts.join(' '))));
      }
      await _refresh();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Delete failed: $e')));
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  static String _formatSize(int? bytes) {
    if (bytes == null || bytes < 0) return 'Unknown size';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  static String _formatDate(DateTime? utc) {
    if (utc == null) return 'Unknown date';
    final local = utc.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }

  static String _kindLabel(CuplivoBackupKind kind) {
    switch (kind) {
      case CuplivoBackupKind.originalFull:
        return 'Original Full (OG)';
      case CuplivoBackupKind.full:
        return 'Full';
      case CuplivoBackupKind.incremental:
        return 'Incremental';
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final configured = context
        .watch<CuplivoIncrementalBackupProvider>()
        .configuredDestinations;
    final totalUsedBytes = CuplivoIncrementalBackupLogic.sumBackupSizesBytes(
      _items.map((item) => item.entry.sizeBytes),
    );
    final storageRatio =
        (totalUsedBytes / CuplivoIncrementalBackupLogic.maxServerBackupBytes)
            .clamp(0.0, 1.0);
    final isNearLimit = storageRatio >= 0.9;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Cleanup Backups'),
        actions: [
          IconButton(
            tooltip: 'Refresh',
            icon: const Icon(Lucide.RefreshCw, size: 20),
            onPressed: _loading || _deleting ? null : _refresh,
          ),
        ],
      ),
      body: Column(
        children: [
          if (configured.length > 1)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: SegmentedButton<CuplivoBackupDestination>(
                segments: const [
                  ButtonSegment(
                    value: CuplivoBackupDestination.webdav,
                    label: Text('WebDAV'),
                  ),
                  ButtonSegment(
                    value: CuplivoBackupDestination.s3,
                    label: Text('S3'),
                  ),
                ],
                selected: {_destination ?? configured.first},
                onSelectionChanged: (sel) {
                  setState(() => _destination = sel.first);
                  _refresh();
                },
              ),
            ),
          if (!_loading && _error == null && _destination != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
              child: Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: isNearLimit
                      ? cs.errorContainer.withValues(alpha: 0.55)
                      : cs.surfaceContainerHighest.withValues(alpha: 0.55),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Lucide.HardDrive,
                          size: 16,
                          color: isNearLimit ? cs.error : cs.primary,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Server backup storage: ${CuplivoIncrementalBackupLogic.formatDecimalBytes(totalUsedBytes)} / 9.6 GB',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: isNearLimit
                                  ? cs.onErrorContainer
                                  : cs.onSurface,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: LinearProgressIndicator(
                        value: storageRatio,
                        minHeight: 6,
                        color: isNearLimit ? cs.error : cs.primary,
                        backgroundColor: cs.surfaceContainerHighest,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest.withValues(alpha: 0.55),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: [
                  Icon(Icons.verified_user_outlined, size: 18, color: cs.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'The newest backup and the original (OG) full backup are protected and cannot be deleted.',
                      style: TextStyle(fontSize: 12.5, color: cs.onSurface),
                    ),
                  ),
                ],
              ),
            ),
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error != null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        _error!,
                        textAlign: TextAlign.center,
                        style: TextStyle(color: cs.onSurfaceVariant),
                      ),
                    ),
                  )
                : _items.isEmpty
                ? Center(
                    child: Text(
                      'No backups found.',
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                    itemCount: _items.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 8),
                    itemBuilder: (context, index) {
                      final item = _items[index];
                      final selected = _selectedIds.contains(item.entry.id);
                      final protected = item.isProtected;
                      return Material(
                        color: cs.surfaceContainerLow,
                        borderRadius: BorderRadius.circular(12),
                        child: CheckboxListTile(
                          value: selected,
                          onChanged: protected || _deleting
                              ? null
                              : (val) {
                                  setState(() {
                                    if (val == true) {
                                      _selectedIds.add(item.entry.id);
                                    } else {
                                      _selectedIds.remove(item.entry.id);
                                    }
                                  });
                                },
                          title: Text(
                            _formatDate(item.entry.timestampUtc),
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          subtitle: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const SizedBox(height: 2),
                              Text(
                                '${_formatSize(item.entry.sizeBytes)} • ${item.entry.fileName}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Wrap(
                                spacing: 6,
                                runSpacing: 4,
                                children: [
                                  _BadgeChip(
                                    label: _kindLabel(item.entry.kind),
                                    color: cs.secondaryContainer,
                                    textColor: cs.onSecondaryContainer,
                                  ),
                                  if (item.isNewest)
                                    _BadgeChip(
                                      label: 'Newest (Protected)',
                                      color: cs.primaryContainer,
                                      textColor: cs.onPrimaryContainer,
                                    ),
                                  if (item.isOriginalFull)
                                    _BadgeChip(
                                      label: 'OG Full (Protected)',
                                      color: cs.tertiaryContainer,
                                      textColor: cs.onTertiaryContainer,
                                    ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: FilledButton.icon(
            onPressed: _selectedIds.isEmpty || _deleting
                ? null
                : _deleteSelected,
            icon: _deleting
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Lucide.Trash2, size: 18),
            label: Text(
              _selectedIds.isEmpty
                  ? 'Select backups to delete'
                  : 'Delete selected (${_selectedIds.length})',
            ),
          ),
        ),
      ),
    );
  }
}

class _BadgeChip extends StatelessWidget {
  const _BadgeChip({
    required this.label,
    required this.color,
    required this.textColor,
  });

  final String label;
  final Color color;
  final Color textColor;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: textColor,
        ),
      ),
    );
  }
}
