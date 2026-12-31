import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/providers/cuplivo_incremental_backup_provider.dart';
import '../../../core/providers/sync_provider.dart';
import '../../../icons/lucide_adapter.dart';

/// Clear banner/button shown whenever Cuplivo's real P2P sync was automatically
/// paused after a backup restore. User must tap it to resume P2P sync.
class P2pSyncPausedBanner extends StatelessWidget {
  const P2pSyncPausedBanner({
    super.key,
    this.margin = const EdgeInsets.only(bottom: 12),
  });

  final EdgeInsetsGeometry margin;

  @override
  Widget build(BuildContext context) {
    final syncProvider = context.watch<SyncProvider?>();
    if (syncProvider == null || !syncProvider.pausedAfterRestore) {
      return const SizedBox.shrink();
    }
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: margin,
      child: Material(
        color: cs.errorContainer,
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: () async {
            await syncProvider.resumeAfterRestore();
            if (!context.mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('P2P sync resumed.')),
            );
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            child: Row(
              children: [
                Icon(
                  Icons.pause_circle_outline,
                  size: 20,
                  color: cs.onErrorContainer,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'P2P sync paused after restore. Tap to resume.',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: cs.onErrorContainer,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Icon(
                  Lucide.Play,
                  size: 16,
                  color: cs.onErrorContainer,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Live progress meter (0%–100% + phase label) shown in Settings and Backup
/// Settings while an incremental backup or date-restore is running.
class IncrementalBackupProgressCard extends StatelessWidget {
  const IncrementalBackupProgressCard({
    super.key,
    this.margin = const EdgeInsets.only(bottom: 12),
  });

  final EdgeInsetsGeometry margin;

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<CuplivoIncrementalBackupProvider?>();
    if (provider == null || !provider.isRunning) {
      return const SizedBox.shrink();
    }
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: margin,
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: cs.primaryContainer.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: cs.primary.withValues(alpha: 0.25),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  provider.isRestoring ? Lucide.Download : Lucide.Upload,
                  size: 18,
                  color: cs.primary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    provider.statusLabel.isEmpty
                        ? (provider.isRestoring
                              ? 'Restoring backup...'
                              : 'Backing up...')
                        : provider.statusLabel,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurface,
                    ),
                  ),
                ),
                Text(
                  '${provider.progressPercent}%',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: cs.primary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: LinearProgressIndicator(
                value: provider.progressFraction,
                minHeight: 7,
                backgroundColor: cs.surfaceContainerHighest,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
