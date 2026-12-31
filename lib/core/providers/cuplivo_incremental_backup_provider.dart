import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/backup.dart';
import '../services/backup/backup_task_progress.dart';
import '../services/backup/cuplivo_incremental_backup_logic.dart';
import 'backup_provider.dart';
import 's3_backup_provider.dart';
import 'settings_provider.dart';

enum CuplivoBackupDestination { webdav, s3 }

class CuplivoManagedBackupItem {
  const CuplivoManagedBackupItem({
    required this.entry,
    required this.rawItem,
    required this.isNewest,
    required this.isOriginalFull,
  });

  final CuplivoRemoteBackupEntry entry;
  final BackupFileItem rawItem;
  final bool isNewest;
  final bool isOriginalFull;

  bool get isProtected => isNewest || isOriginalFull;
}

class CuplivoDeleteResult {
  const CuplivoDeleteResult({
    required this.deletedCount,
    required this.refusedProtectedCount,
  });

  final int deletedCount;
  final int refusedProtectedCount;
}

class CuplivoRestoreByDateResult {
  const CuplivoRestoreByDateResult({
    required this.restoredBackupCount,
    required this.cutoffUtc,
  });

  final int restoredBackupCount;
  final DateTime cutoffUtc;
}

/// Manages Cuplivo's unencrypted incremental WebDAV/S3 backups, automatic
/// background/close triggers, live progress meter, cleanup protection, and
/// restore-by-date.
class CuplivoIncrementalBackupProvider extends ChangeNotifier {
  CuplivoIncrementalBackupProvider({
    required SettingsProvider settingsProvider,
    required BackupProvider webDavProvider,
    required S3BackupProvider s3Provider,
  }) : _settings = settingsProvider,
       _webDav = webDavProvider,
       _s3 = s3Provider {
    unawaited(loadLocalState());
  }

  final SettingsProvider _settings;
  final BackupProvider _webDav;
  final S3BackupProvider _s3;

  bool _loaded = false;
  DateTime? _lastSuccessfulBackupUtc;
  bool _hasOriginalFullBackup = false;
  int _messagesSinceLastBackup = 0;

  // Single-flight mutex so two backups/restores never run concurrently.
  bool _isRunning = false;
  bool _isRestoring = false;
  double _progressFraction = 0.0;
  String _statusLabel = '';
  String? _lastError;

  DateTime? get lastSuccessfulBackupUtc => _lastSuccessfulBackupUtc;
  bool get hasOriginalFullBackup => _hasOriginalFullBackup;
  int get messagesSinceLastBackup => _messagesSinceLastBackup;
  bool get isRunning => _isRunning;
  bool get isBackingUp => _isRunning && !_isRestoring;
  bool get isRestoring => _isRunning && _isRestoring;
  double get progressFraction => _progressFraction.clamp(0.0, 1.0);
  int get progressPercent => (progressFraction * 100).round().clamp(0, 100);
  String get statusLabel => _statusLabel;
  String? get lastError => _lastError;

  bool get isWebDavConfigured => _settings.webDavConfig.url.trim().isNotEmpty;

  bool get isS3Configured {
    final s3 = _settings.s3Config;
    return s3.endpoint.trim().isNotEmpty &&
        s3.bucket.trim().isNotEmpty &&
        s3.accessKeyId.trim().isNotEmpty &&
        s3.secretAccessKey.trim().isNotEmpty;
  }

  bool get hasAnyDestinationConfigured => isWebDavConfigured || isS3Configured;

  List<CuplivoBackupDestination> get configuredDestinations => [
    if (isWebDavConfigured) CuplivoBackupDestination.webdav,
    if (isS3Configured) CuplivoBackupDestination.s3,
  ];

  Future<void> loadLocalState() async {
    if (_loaded) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final lastUs = prefs.getInt(
        CuplivoBackupLocalKeys.lastSuccessfulBackupUtcUs,
      );
      _lastSuccessfulBackupUtc = lastUs != null
          ? DateTime.fromMicrosecondsSinceEpoch(lastUs, isUtc: true)
          : null;
      _hasOriginalFullBackup =
          prefs.getBool(CuplivoBackupLocalKeys.hasOriginalFullBackup) ??
          (_lastSuccessfulBackupUtc != null);
      _messagesSinceLastBackup =
          prefs.getInt(CuplivoBackupLocalKeys.messagesSinceLastBackup) ?? 0;
      _loaded = true;
      notifyListeners();
    } catch (_) {
      _loaded = true;
    }
  }

  /// Called whenever the user sends a new chat message.
  Future<void> recordUserMessageSent() async {
    await loadLocalState();
    _messagesSinceLastBackup++;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(
        CuplivoBackupLocalKeys.messagesSinceLastBackup,
        _messagesSinceLastBackup,
      );
    } catch (_) {}
    notifyListeners();
  }

  /// Called when the app transitions to background or is closed.
  Future<void> onAppBackgroundOrClose() async {
    await loadLocalState();
    try {
      await _settings.loaded;
    } catch (_) {}
    if (_isRunning || !hasAnyDestinationConfigured) return;
    final shouldRun = CuplivoIncrementalBackupLogic.shouldTriggerAutoBackup(
      messagesSinceLastBackup: _messagesSinceLastBackup,
      lastSuccessfulBackupUtc: _lastSuccessfulBackupUtc,
      nowUtc: DateTime.now().toUtc(),
    );
    if (!shouldRun) return;
    await runIncrementalBackup(automatic: true);
  }

  /// Runs a full OG backup (first time) or an incremental backup (subsequent
  /// times) to all configured WebDAV/S3 destinations, unencrypted with secrets
  /// stripped.
  Future<bool> runIncrementalBackup({
    bool automatic = false,
    CuplivoBackupDestination? onlyDestination,
  }) async {
    await loadLocalState();
    if (_isRunning) return false;

    final targets = onlyDestination != null
        ? [onlyDestination]
        : configuredDestinations;
    if (targets.isEmpty) {
      _lastError = 'No WebDAV or S3 backup destination configured.';
      notifyListeners();
      return false;
    }

    _isRunning = true;
    _isRestoring = false;
    _lastError = null;
    _progressFraction = 0.02;
    final isOriginalFull =
        !_hasOriginalFullBackup || _lastSuccessfulBackupUtc == null;
    _statusLabel = isOriginalFull
        ? 'Preparing original full backup...'
        : 'Preparing incremental backup...';
    notifyListeners();

    // Capture timestamp BEFORE snapshotting so messages sent during upload are
    // not missed by the next incremental backup.
    final snapshotStartedAtUtc = DateTime.now().toUtc();
    final incrementalSince = isOriginalFull ? null : _lastSuccessfulBackupUtc;
    final archiveName = CuplivoIncrementalBackupLogic.buildArchiveFileName(
      isOriginalFull: isOriginalFull,
      snapshotStartedAtUtc: snapshotStartedAtUtc,
    );

    try {
      final totalTargets = targets.length;
      for (var i = 0; i < totalTargets; i++) {
        final dest = targets[i];
        final sliceStart = i / totalTargets;
        final sliceSpan = 1.0 / totalTargets;
        final destLabel = dest == CuplivoBackupDestination.webdav
            ? 'WebDAV'
            : 'S3';

        void onProgress(BackupProgress p) {
          final mapped = _mapBackupProgress(p);
          _progressFraction = (sliceStart + mapped.fraction * sliceSpan).clamp(
            0.0,
            0.99,
          );
          _statusLabel = '$destLabel: ${mapped.label}';
          notifyListeners();
        }

        bool ok;
        if (dest == CuplivoBackupDestination.webdav) {
          ok = await _webDav.backup(
            _settings.webDavConfig,
            password: null,
            bypassEncryptionPreference: true,
            stripSecretsWhenUnencrypted: true,
            incrementalSinceUtc: incrementalSince,
            archiveNameOverride: archiveName,
            onProgress: onProgress,
          );
          if (!ok) {
            throw CuplivoServerStorageLimitException(
              _webDav.message ?? 'WebDAV backup failed',
            );
          }
        } else {
          ok = await _s3.backup(
            _settings.s3Config,
            password: null,
            bypassEncryptionPreference: true,
            stripSecretsWhenUnencrypted: true,
            incrementalSinceUtc: incrementalSince,
            archiveNameOverride: archiveName,
            onProgress: onProgress,
          );
          if (!ok) {
            throw CuplivoServerStorageLimitException(
              _s3.message ?? 'S3 backup failed',
            );
          }
        }
      }

      // Only update local lastSuccessfulBackupUtc AFTER full success!
      _lastSuccessfulBackupUtc = snapshotStartedAtUtc;
      _hasOriginalFullBackup = true;
      _messagesSinceLastBackup = 0;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(
        CuplivoBackupLocalKeys.lastSuccessfulBackupUtcUs,
        snapshotStartedAtUtc.microsecondsSinceEpoch,
      );
      await prefs.setBool(CuplivoBackupLocalKeys.hasOriginalFullBackup, true);
      await prefs.setInt(CuplivoBackupLocalKeys.messagesSinceLastBackup, 0);

      _progressFraction = 1.0;
      _statusLabel = isOriginalFull
          ? 'Original full backup complete'
          : 'Incremental backup complete';
      notifyListeners();
      return true;
    } catch (e) {
      _lastError = e.toString();
      _statusLabel = 'Backup failed';
      notifyListeners();
      return false;
    } finally {
      _isRunning = false;
      _isRestoring = false;
      notifyListeners();
    }
  }

  /// Fetches the live backup list from WebDAV or S3, sorted newest-first with
  /// filename UTC timestamp precedence and OG/newest protection flags.
  Future<List<CuplivoManagedBackupItem>> listRemoteBackups(
    CuplivoBackupDestination destination,
  ) async {
    final rawItems = destination == CuplivoBackupDestination.webdav
        ? await _webDav.listRemote(_settings.webDavConfig)
        : await _s3.listRemote(_settings.s3Config);

    final byId = <String, BackupFileItem>{};
    final entries = <CuplivoRemoteBackupEntry>[];
    for (final item in rawItems) {
      final id = item.href.toString();
      byId[id] = item;
      final name = item.displayName;
      entries.add(
        CuplivoRemoteBackupEntry(
          id: id,
          fileName: name,
          kind: CuplivoIncrementalBackupLogic.classifyBackupKind(name),
          timestampUtc: CuplivoIncrementalBackupLogic.extractBackupTimestampUtc(
            name,
            serverLastModified: item.lastModified,
          ),
          sizeBytes: item.size >= 0 ? item.size : null,
        ),
      );
    }

    final sorted = CuplivoIncrementalBackupLogic.sortNewestFirst(entries);
    final protection = CuplivoIncrementalBackupLogic.identifyProtectedBackups(
      sorted,
    );

    return [
      for (final entry in sorted)
        CuplivoManagedBackupItem(
          entry: entry,
          rawItem: byId[entry.id]!,
          isNewest: entry.id == protection.newestId,
          isOriginalFull: entry.id == protection.originalFullId,
        ),
    ];
  }

  /// Re-fetches the live remote backup list immediately before deleting, then
  /// refuses to delete the newest backup and the original/OG full backup.
  Future<CuplivoDeleteResult> deleteRemoteBackups({
    required CuplivoBackupDestination destination,
    required Set<String> selectedIds,
  }) async {
    if (selectedIds.isEmpty) {
      return const CuplivoDeleteResult(
        deletedCount: 0,
        refusedProtectedCount: 0,
      );
    }

    // Re-fetch live list from server so stale UI cache cannot bypass protection.
    final liveItems = await listRemoteBackups(destination);
    final liveById = {for (final item in liveItems) item.entry.id: item};

    var deleted = 0;
    var refused = 0;
    for (final id in selectedIds) {
      final item = liveById[id];
      if (item == null) continue;
      if (item.isProtected) {
        refused++;
        continue;
      }
      if (destination == CuplivoBackupDestination.webdav) {
        await _webDav.deleteItem(_settings.webDavConfig, item.rawItem);
      } else {
        await _s3.deleteItem(_settings.s3Config, item.rawItem);
      }
      deleted++;
    }

    return CuplivoDeleteResult(
      deletedCount: deleted,
      refusedProtectedCount: refused,
    );
  }

  /// Restores all chats, messages, and attachments from [localDate] onward
  /// chronologically in merge mode without modifying local
  /// [lastSuccessfulBackupUtc].
  Future<CuplivoRestoreByDateResult> restoreEverythingAfterDate({
    required CuplivoBackupDestination destination,
    required DateTime localDate,
  }) async {
    await loadLocalState();
    if (_isRunning) {
      throw StateError('A backup or restore is already running.');
    }

    _isRunning = true;
    _isRestoring = true;
    _lastError = null;
    _progressFraction = 0.02;
    _statusLabel = 'Fetching backup list...';
    notifyListeners();

    try {
      final liveItems = await listRemoteBackups(destination);
      final byId = {for (final item in liveItems) item.entry.id: item};
      final planned = CuplivoIncrementalBackupLogic.planRestoreByDate(
        liveItems.map((e) => e.entry),
        localDate,
      );

      if (planned.plan.isEmpty) {
        _progressFraction = 1.0;
        _statusLabel = 'No backups found on or after selected date';
        notifyListeners();
        return CuplivoRestoreByDateResult(
          restoredBackupCount: 0,
          cutoffUtc: planned.cutoffUtc,
        );
      }

      final total = planned.plan.length;
      for (var i = 0; i < total; i++) {
        final entry = planned.plan[i];
        final managed = byId[entry.id]!;
        final sliceStart = i / total;
        final sliceSpan = 1.0 / total;

        void onProgress(BackupProgress p) {
          final mapped = _mapRestoreProgress(p);
          _progressFraction = (sliceStart + mapped.fraction * sliceSpan).clamp(
            0.0,
            0.99,
          );
          _statusLabel = 'Restoring (${i + 1}/$total): ${mapped.label}';
          notifyListeners();
        }

        if (destination == CuplivoBackupDestination.webdav) {
          await _webDav.restoreFromItem(
            _settings.webDavConfig,
            managed.rawItem,
            mode: RestoreMode.merge,
            restoreAfterUtc: planned.cutoffUtc,
            skipSettingsRestore: true,
            onProgress: onProgress,
          );
        } else {
          await _s3.restoreFromItem(
            _settings.s3Config,
            managed.rawItem,
            mode: RestoreMode.merge,
            restoreAfterUtc: planned.cutoffUtc,
            skipSettingsRestore: true,
            onProgress: onProgress,
          );
        }
      }

      // Deliberately leave _lastSuccessfulBackupUtc unchanged on restore!
      _progressFraction = 1.0;
      _statusLabel = 'Restore complete';
      notifyListeners();
      return CuplivoRestoreByDateResult(
        restoredBackupCount: total,
        cutoffUtc: planned.cutoffUtc,
      );
    } catch (e) {
      _lastError = e.toString();
      _statusLabel = 'Restore failed';
      notifyListeners();
      rethrow;
    } finally {
      _isRunning = false;
      _isRestoring = false;
      notifyListeners();
    }
  }

  static ({double fraction, String label}) _mapBackupProgress(
    BackupProgress p,
  ) {
    final f = p.fraction ?? 0.5;
    switch (p.phase) {
      case BackupPhase.preparing:
        return (fraction: 0.05, label: 'Preparing...');
      case BackupPhase.snapshottingDatabase:
        return (fraction: 0.15 + f * 0.15, label: 'Snapshotting chats...');
      case BackupPhase.scanning:
        return (fraction: 0.30 + f * 0.10, label: 'Scanning attachments...');
      case BackupPhase.packing:
        return (fraction: 0.40 + f * 0.25, label: 'Packing archive...');
      case BackupPhase.verifying:
        return (fraction: 0.65 + f * 0.03, label: 'Verifying archive...');
      case BackupPhase.listingRemote:
        return (fraction: 0.68, label: 'Checking server storage limit...');
      case BackupPhase.uploading:
        return (fraction: 0.70 + f * 0.28, label: 'Uploading...');
      case BackupPhase.finalizing:
        return (fraction: 0.99, label: 'Finalizing...');
      default:
        return (fraction: 0.50, label: 'Backing up...');
    }
  }

  static ({double fraction, String label}) _mapRestoreProgress(
    BackupProgress p,
  ) {
    final f = p.fraction ?? 0.5;
    switch (p.phase) {
      case BackupPhase.downloading:
        return (fraction: 0.05 + f * 0.35, label: 'Downloading...');
      case BackupPhase.extracting:
        return (fraction: 0.40 + f * 0.20, label: 'Extracting...');
      case BackupPhase.validating:
      case BackupPhase.checkingDatabase:
      case BackupPhase.readingSettings:
        return (fraction: 0.65, label: 'Validating...');
      case BackupPhase.committing:
      case BackupPhase.importingSessions:
      case BackupPhase.importingMessages:
      case BackupPhase.materializingFiles:
        return (fraction: 0.70 + f * 0.25, label: 'Merging data...');
      case BackupPhase.finalizing:
        return (fraction: 0.98, label: 'Finalizing...');
      default:
        return (fraction: 0.50, label: 'Restoring...');
    }
  }
}
