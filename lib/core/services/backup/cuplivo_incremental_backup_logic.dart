import 'dart:convert';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart' as sqlite;

/// Classification of a Cuplivo WebDAV/S3 backup archive.
enum CuplivoBackupKind {
  /// The first full ("OG") backup archive. Protected from deletion.
  originalFull,

  /// A regular full backup archive.
  full,

  /// An incremental backup archive containing only changes since the last
  /// successful backup (plus older attachments referenced by those changes).
  incremental,
}

/// Metadata for a single remote WebDAV/S3 backup entry.
class CuplivoRemoteBackupEntry {
  const CuplivoRemoteBackupEntry({
    required this.id,
    required this.fileName,
    required this.kind,
    required this.timestampUtc,
    this.sizeBytes,
  });

  /// Stable identifier (href / S3 key).
  final String id;
  final String fileName;
  final CuplivoBackupKind kind;

  /// Effective UTC timestamp (filename timestamp preferred over server mtime).
  final DateTime? timestampUtc;
  final int? sizeBytes;
}

/// Device-local SharedPreferences keys for Cuplivo incremental backups and
/// P2P sync pause-on-restore state.
///
/// Stored exclusively in SharedPreferences (completely outside Cuplivo's
/// SQLite BusinessRepository / settings.json) so they are never written into
/// backup ZIPs and never overwritten on restore.
final class CuplivoBackupLocalKeys {
  const CuplivoBackupLocalKeys._();

  static const String lastSuccessfulBackupUtcUs =
      'cuplivo_inc_last_successful_backup_utc_us_v1';
  static const String hasOriginalFullBackup =
      'cuplivo_inc_has_og_full_backup_v1';
  static const String messagesSinceLastBackup =
      'cuplivo_inc_messages_since_backup_v1';
  static const String p2pSyncPausedAfterRestore =
      'cuplivo_p2p_sync_paused_after_restore_v1';
}

/// Thrown when uploading a backup archive would push total server backup
/// storage over [CuplivoIncrementalBackupLogic.maxServerBackupBytes] (9.6 GB).
class CuplivoServerStorageLimitException implements Exception {
  const CuplivoServerStorageLimitException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Result of checking whether a new backup archive fits under the hard
/// 9.6 GB server backup storage cap.
class CuplivoServerStorageCheck {
  const CuplivoServerStorageCheck({
    required this.allowed,
    required this.existingBytes,
    required this.newBackupBytes,
    required this.projectedTotalBytes,
    required this.limitBytes,
    this.errorMessage,
  });

  final bool allowed;
  final int existingBytes;
  final int newBackupBytes;
  final int projectedTotalBytes;
  final int limitBytes;
  final String? errorMessage;
}

/// Pure, unit-testable incremental backup, cleanup protection, restore-by-date,
/// server storage limit, and secret-stripping logic tailored specifically for Cuplivo.
final class CuplivoIncrementalBackupLogic {
  const CuplivoIncrementalBackupLogic._();

  /// Hard server backup storage cap: 9.6 GB (base-10 bytes) so total server
  /// backups stay safely below Cloudflare R2's 10 GB free tier.
  static const int maxServerBackupBytes = 9600000000;

  /// Sums server backup file sizes, defensively treating null or negative sizes as 0.
  static int sumBackupSizesBytes(Iterable<int?> sizes) {
    var total = 0;
    for (final size in sizes) {
      if (size != null && size > 0) {
        total += size;
      }
    }
    return total;
  }

  /// Formats a byte count using base-10 units (KB / MB / GB) to match the
  /// 9.6 GB server storage cap.
  static String formatDecimalBytes(int bytes) {
    final safe = bytes < 0 ? 0 : bytes;
    if (safe == maxServerBackupBytes) return '9.6 GB';
    if (safe < 1000) return '$safe B';
    if (safe < 1000000) {
      return '${(safe / 1000).toStringAsFixed(1)} KB';
    }
    if (safe < 1000000000) {
      return '${(safe / 1000000).toStringAsFixed(2)} MB';
    }
    return '${(safe / 1000000000).toStringAsFixed(2)} GB';
  }

  /// Checks whether uploading [newBackupBytes] on top of [existingTotalBytes]
  /// stays within [limitBytes] (defaults to [maxServerBackupBytes] = 9.6 GB).
  static CuplivoServerStorageCheck checkServerStorageLimit({
    required int existingTotalBytes,
    required int newBackupBytes,
    int limitBytes = maxServerBackupBytes,
  }) {
    final existing = existingTotalBytes < 0 ? 0 : existingTotalBytes;
    final incoming = newBackupBytes < 0 ? 0 : newBackupBytes;
    final limit = limitBytes < 0 ? 0 : limitBytes;
    final projected = existing + incoming;
    final allowed = projected <= limit;
    if (allowed) {
      return CuplivoServerStorageCheck(
        allowed: true,
        existingBytes: existing,
        newBackupBytes: incoming,
        projectedTotalBytes: projected,
        limitBytes: limit,
      );
    }
    final limitLabel = limit == maxServerBackupBytes
        ? '9.6 GB'
        : formatDecimalBytes(limit);
    final errorMessage =
        'Backup blocked: server backups would reach ${formatDecimalBytes(projected)} '
        '(${formatDecimalBytes(existing)} existing + ${formatDecimalBytes(incoming)} new), '
        'which exceeds the $limitLabel server limit. '
        'Please delete old backups in Cleanup Backups and try again.';
    return CuplivoServerStorageCheck(
      allowed: false,
      existingBytes: existing,
      newBackupBytes: incoming,
      projectedTotalBytes: projected,
      limitBytes: limit,
      errorMessage: errorMessage,
    );
  }

  static const int autoBackupMessageThreshold = 5;
  static const Duration autoBackupInterval = Duration(hours: 10);

  static const String fullOgPrefix = 'cuplivo_backup_full_og_';
  static const String incrementalPrefix = 'cuplivo_backup_inc_';

  /// Formats a UTC timestamp for filenames: 2026-12-23T12-30-45.123456Z.
  static String formatUtcTimestampForFileName(DateTime utcTime) {
    final normalized = utcTime.toUtc();
    return normalized.toIso8601String().replaceAll(':', '-');
  }

  /// Builds the archive filename for the first OG full backup or a subsequent
  /// incremental backup.
  static String buildArchiveFileName({
    required bool isOriginalFull,
    required DateTime snapshotStartedAtUtc,
  }) {
    final stamp = formatUtcTimestampForFileName(snapshotStartedAtUtc);
    final prefix = isOriginalFull ? fullOgPrefix : incrementalPrefix;
    return '$prefix$stamp.zip';
  }

  /// Classifies a backup filename into originalFull, incremental, or full.
  static CuplivoBackupKind classifyBackupKind(String fileName) {
    final lower = fileName.toLowerCase();
    if (lower.startsWith(fullOgPrefix) ||
        lower.startsWith('kelivo_backup_full_og_')) {
      return CuplivoBackupKind.originalFull;
    }
    if (lower.startsWith(incrementalPrefix) ||
        lower.startsWith('kelivo_backup_inc_')) {
      return CuplivoBackupKind.incremental;
    }
    return CuplivoBackupKind.full;
  }

  static final RegExp _filenameTimestampPattern = RegExp(
    r'^(?:cuplivo|kelivo)_backup_(?:(?:full_og|inc|full)_)?'
    r'(\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}(?:\.\d+)?Z?)\.(?:zip|kbackup)$',
    caseSensitive: false,
  );

  /// Extracts the UTC timestamp from [fileName], preferring the embedded
  /// filename timestamp over [serverLastModified] so server clock skew cannot
  /// alter newest/OG protection or restore-by-date ordering.
  static DateTime? extractBackupTimestampUtc(
    String fileName, {
    DateTime? serverLastModified,
  }) {
    final match = _filenameTimestampPattern.firstMatch(fileName.trim());
    if (match != null) {
      final raw = match.group(1)!;
      final normalized = raw.replaceAllMapped(
        RegExp(r'T(\d{2})-(\d{2})-(\d{2})', caseSensitive: false),
        (m) => 'T${m[1]}:${m[2]}:${m[3]}',
      );
      final parsed = DateTime.tryParse(normalized);
      if (parsed != null) return parsed.toUtc();
    }
    return serverLastModified?.toUtc();
  }

  /// Sorts backup entries newest-first by effective UTC timestamp.
  /// Entries without a timestamp are placed at the end.
  static List<CuplivoRemoteBackupEntry> sortNewestFirst(
    Iterable<CuplivoRemoteBackupEntry> entries,
  ) {
    final list = entries.toList();
    list.sort((a, b) {
      final ta = a.timestampUtc;
      final tb = b.timestampUtc;
      if (ta != null && tb != null) {
        final cmp = tb.compareTo(ta);
        if (cmp != 0) return cmp;
      } else if (ta != null) {
        return -1;
      } else if (tb != null) {
        return 1;
      }
      return b.fileName.compareTo(a.fileName);
    });
    return list;
  }

  /// Identifies backup IDs that must NEVER be deleted:
  /// 1. The newest backup.
  /// 2. The original/OG (first) full backup.
  static ({String? newestId, String? originalFullId, Set<String> protectedIds})
  identifyProtectedBackups(Iterable<CuplivoRemoteBackupEntry> entries) {
    final sorted = sortNewestFirst(entries);
    if (sorted.isEmpty) {
      return (newestId: null, originalFullId: null, protectedIds: const {});
    }
    final newestId = sorted.first.id;

    // Original/OG full backup: earliest explicit originalFull; otherwise
    // earliest full backup (oldest by timestamp).
    CuplivoRemoteBackupEntry? og;
    final explicitOgs = sorted
        .where((e) => e.kind == CuplivoBackupKind.originalFull)
        .toList();
    if (explicitOgs.isNotEmpty) {
      og = explicitOgs.last;
    } else {
      final fulls = sorted
          .where((e) => e.kind == CuplivoBackupKind.full)
          .toList();
      if (fulls.isNotEmpty) {
        og = fulls.last;
      }
    }

    final protectedIds = <String>{newestId};
    if (og != null) {
      protectedIds.add(og.id);
    }
    return (
      newestId: newestId,
      originalFullId: og?.id,
      protectedIds: protectedIds,
    );
  }

  /// Evaluates whether an automatic background/close backup should trigger.
  static bool shouldTriggerAutoBackup({
    required int messagesSinceLastBackup,
    required DateTime? lastSuccessfulBackupUtc,
    required DateTime nowUtc,
  }) {
    if (messagesSinceLastBackup >= autoBackupMessageThreshold) {
      return true;
    }
    if (lastSuccessfulBackupUtc != null &&
        nowUtc.toUtc().difference(lastSuccessfulBackupUtc.toUtc()) >=
            autoBackupInterval) {
      return true;
    }
    return false;
  }

  /// Plans which backups to restore (chronologically, oldest first) for
  /// "Restore everything after this date".
  ///
  /// Skips non-backup or unparseable files that carry no timestamp.
  static ({DateTime cutoffUtc, List<CuplivoRemoteBackupEntry> plan})
  planRestoreByDate(
    Iterable<CuplivoRemoteBackupEntry> entries,
    DateTime localDate,
  ) {
    final localMidnight = DateTime(
      localDate.year,
      localDate.month,
      localDate.day,
    );
    final cutoffUtc = localMidnight.toUtc();
    final selected = <CuplivoRemoteBackupEntry>[];
    for (final entry in entries) {
      final ts = entry.timestampUtc;
      if (ts == null) continue;
      if (!ts.isBefore(cutoffUtc)) {
        selected.add(entry);
      }
    }
    selected.sort((a, b) {
      final cmp = a.timestampUtc!.compareTo(b.timestampUtc!);
      if (cmp != 0) return cmp;
      return a.fileName.compareTo(b.fileName);
    });
    return (cutoffUtc: cutoffUtc, plan: selected);
  }

  // ---- Secret stripping for unencrypted backups (Cuplivo-specific) ----

  static const Set<String> _secretPreferenceKeys = {
    'environment_variables_v1',
    'global_proxy_username_v1',
    'global_proxy_password_v1',
    'webdav_config_v1',
    's3_config_v1',
  };

  static const Set<String> _secretJsonPreferenceKeys = {
    'provider_configs_v1',
    'providers_v1',
    'mcp_servers_v1',
    'search_services_v1',
    'tts_services_v1',
    'asr_services_v1',
  };

  static const Set<String> _secretFieldNames = {
    'apikey',
    'api_key',
    'apikeys',
    'api_keys',
    'oauthcredentials',
    'oauth_credentials',
    'oauth',
    'oauthclient',
    'oauth_client',
    'customheaders',
    'custom_headers',
    'headers',
    'balanceheaders',
    'balance_headers',
    'balancerequestheaders',
    'balance_request_headers',
    'env',
    'environmentvariables',
    'environment_variables',
    'token',
    'accesstoken',
    'access_token',
    'refreshtoken',
    'refresh_token',
    'secret',
    'secretkey',
    'secret_key',
    'secretaccesskey',
    'secret_access_key',
    'accesskey',
    'access_key',
    'accesskeyid',
    'access_key_id',
    'appkey',
    'app_key',
    'password',
    'authorization',
    'bearertoken',
    'bearer_token',
    'clientsecret',
    'client_secret',
  };

  /// Recursively strips secret fields from a decoded JSON value while keeping
  /// the surrounding structure intact so Cuplivo's settings router can still
  /// parse and restore providers/services cleanly.
  static dynamic scrubSecretsFromJsonValue(dynamic value) {
    if (value is Map) {
      final out = <String, dynamic>{};
      for (final entry in value.entries) {
        final keyStr = entry.key.toString();
        final lower = keyStr.toLowerCase();
        if (_secretFieldNames.contains(lower)) {
          if (entry.value is List) {
            out[keyStr] = const <dynamic>[];
          } else if (entry.value is Map) {
            out[keyStr] = const <String, dynamic>{};
          } else if (entry.value is String) {
            out[keyStr] = '';
          }
          // Omit null/other secret values cleanly.
          continue;
        }
        out[keyStr] = scrubSecretsFromJsonValue(entry.value);
      }
      return out;
    }
    if (value is List) {
      return [for (final item in value) scrubSecretsFromJsonValue(item)];
    }
    return value;
  }

  /// Strips API keys, MCP tokens/headers/env, search/speech API keys, and
  /// environment variables from Cuplivo's exported settings.json map.
  static Map<String, dynamic> stripSecretsFromExportedSettings(
    Map<String, dynamic> settings,
  ) {
    final cleaned = <String, dynamic>{};
    for (final entry in settings.entries) {
      final key = entry.key;
      if (_secretPreferenceKeys.contains(key)) {
        continue;
      }
      if (_secretJsonPreferenceKeys.contains(key)) {
        final raw = entry.value;
        if (raw is String && raw.trim().isNotEmpty) {
          try {
            final decoded = jsonDecode(raw);
            cleaned[key] = jsonEncode(scrubSecretsFromJsonValue(decoded));
          } catch (_) {
            // If malformed, drop rather than risk leaking secrets.
          }
        } else if (raw is Map || raw is List) {
          cleaned[key] = scrubSecretsFromJsonValue(raw);
        }
        continue;
      }
      cleaned[key] = entry.value;
    }
    return cleaned;
  }

  /// Strips plaintext secrets from a temporary snapshot SQLite database file
  /// before packing into an unencrypted backup ZIP.
  static void stripSecretsFromBackupDatabase(File dbFile) {
    if (!dbFile.existsSync()) return;
    final db = sqlite.sqlite3.open(dbFile.path);
    try {
      db.execute('PRAGMA secure_delete = ON;');
      final existingTables = {
        for (final row in db.select(
          "SELECT name FROM sqlite_master WHERE type = 'table'",
        ))
          row['name'] as String,
      };

      // 1. Scrub JSON payload column in business entity tables that hold keys.
      const secretEntityTables = [
        'provider_rows',
        'mcp_server_rows',
        'search_service_rows',
        'tts_service_rows',
      ];
      for (final table in secretEntityTables) {
        if (!existingTables.contains(table)) continue;
        final cols = {
          for (final row in db.select('PRAGMA table_info("$table")'))
            row['name'] as String,
        };
        if (!cols.contains('payload')) continue;
        final String pkExpr;
        if (cols.contains('id')) {
          pkExpr = '"id"';
        } else if (cols.contains('provider_key')) {
          pkExpr = '"provider_key"';
        } else {
          pkExpr = 'rowid';
        }
        final rows = db.select('SELECT $pkExpr AS _pk, payload FROM "$table"');
        final update = db.prepare(
          'UPDATE "$table" SET payload = ? WHERE $pkExpr = ?',
        );
        try {
          for (final row in rows) {
            final pk = row['_pk'];
            final payload = row['payload'];
            if (payload is! String || payload.trim().isEmpty) continue;
            try {
              final decoded = jsonDecode(payload);
              final scrubbed = jsonEncode(scrubSecretsFromJsonValue(decoded));
              if (scrubbed != payload) {
                update.execute([scrubbed, pk]);
              }
            } catch (_) {
              // Keep non-JSON payloads untouched if any.
            }
          }
        } finally {
          update.close();
        }
      }

      // 2. Remove secret preference rows & scrub asr_services_v1 in preference_rows.
      if (existingTables.contains('preference_rows')) {
        final del = db.prepare('DELETE FROM preference_rows WHERE key = ?');
        try {
          for (final key in _secretPreferenceKeys) {
            del.execute([key]);
          }
        } finally {
          del.close();
        }
        for (final prefKey in _secretJsonPreferenceKeys) {
          final prefRows = db.select(
            'SELECT key, value FROM preference_rows WHERE key = ?',
            [prefKey],
          );
          if (prefRows.isEmpty) continue;
          final raw = prefRows.first['value'];
          if (raw is String && raw.trim().isNotEmpty) {
            try {
              final decoded = jsonDecode(raw);
              final scrubbed = jsonEncode(scrubSecretsFromJsonValue(decoded));
              db.execute(
                'UPDATE preference_rows SET value = ? WHERE key = ?',
                [scrubbed, prefKey],
              );
            } catch (_) {
              db.execute(
                'DELETE FROM preference_rows WHERE key = ?',
                [prefKey],
              );
            }
          }
        }
      }
    } finally {
      db.close();
    }
  }

  /// Prunes a temporary snapshot SQLite database for either:
  /// - Incremental backup ([strictlyAfter] = true): keeps rows with effective
  ///   timestamp > [cutoffUtc].
  /// - Restore-by-date ([strictlyAfter] = false): keeps rows with effective
  ///   timestamp >= [cutoffUtc].
  ///
  /// Returns the updated counts AND the set of relative asset paths referenced
  /// by surviving messages/assets so older referenced attachments are preserved.
  static ({
    int conversationCount,
    int messageCount,
    Set<String> referencedAssetPaths,
  })
  pruneSnapshotDatabaseByTime(
    File dbFile, {
    required DateTime cutoffUtc,
    required bool strictlyAfter,
  }) {
    final cutoffUs = cutoffUtc.toUtc().microsecondsSinceEpoch;
    final op = strictlyAfter ? '<=' : '<';
    final db = sqlite.sqlite3.open(dbFile.path);
    try {
      db.execute('PRAGMA foreign_keys = ON;');
      db.execute('PRAGMA secure_delete = ON;');

      final existingTables = {
        for (final row in db.select(
          "SELECT name FROM sqlite_master WHERE type = 'table'",
        ))
          row['name'] as String,
      };

      // 0. Remove generation_run_rows targeting messages that are about to be
      // pruned. generation_run_rows.target_revision_id references
      // message_rows(id) WITHOUT ON DELETE CASCADE (DEFERRABLE INITIALLY
      // DEFERRED), so deleting message_rows directly would fail FK checks on
      // commit after any real chat generation!
      if (existingTables.contains('generation_run_rows')) {
        db.execute(
          'DELETE FROM generation_run_rows '
          'WHERE target_revision_id IN ('
          '  SELECT id FROM message_rows '
          '  WHERE COALESCE(updated_at, timestamp) $op ?'
          ')',
          [cutoffUs],
        );
      }

      // 1. Delete messages older than cutoff (effective time = COALESCE(updated_at, timestamp)).
      // Cascading FKs remove dependent message_part_rows, message_asset_rows,
      // provider_artifact_rows, and message_prompt_rows.
      db.execute(
        'DELETE FROM message_rows WHERE COALESCE(updated_at, timestamp) $op ?',
        [cutoffUs],
      );

      // 2. Delete conversations that have no surviving messages and weren't
      // created/updated after the cutoff.
      db.execute(
        'DELETE FROM conversation_rows '
        'WHERE updated_at $op ? AND created_at $op ? '
        'AND id NOT IN (SELECT DISTINCT conversation_id FROM message_rows)',
        [cutoffUs, cutoffUs],
      );

      // 3. Delete unreferenced assets that are also older than cutoff.
      if (existingTables.contains('asset_rows') &&
          existingTables.contains('message_asset_rows')) {
        db.execute(
          'DELETE FROM asset_rows '
          'WHERE created_at $op ? AND last_referenced_at $op ? '
          'AND id NOT IN (SELECT DISTINCT asset_id FROM message_asset_rows)',
          [cutoffUs, cutoffUs],
        );
      }

      // 4. Collect all asset paths referenced by surviving rows (even if the
      // underlying file's mtime is older than cutoff!).
      final referenced = <String>{};
      void addCandidatePath(String? raw) {
        if (raw == null || raw.trim().isEmpty) return;
        final trimmed = raw.trim();
        if (trimmed.startsWith('kelivo-file:///')) {
          final uri = Uri.tryParse(trimmed);
          if (uri != null && uri.pathSegments.isNotEmpty) {
            referenced.add(uri.pathSegments.join('/'));
          }
          return;
        }
        final normalized = trimmed.replaceAll('\\', '/');
        for (final root in const [
          'upload/',
          'images/',
          'avatars/',
          'files/',
          'attachments/',
          'generations/',
          'sessions/',
          'workspaces/',
        ]) {
          final idx = normalized.indexOf(root);
          if (idx >= 0) {
            referenced.add(normalized.substring(idx));
            return;
          }
        }
        if (!normalized.startsWith('/')) {
          referenced.add(normalized);
        }
      }

      if (existingTables.contains('asset_rows')) {
        for (final row in db.select(
          'SELECT path, thumbnail_path FROM asset_rows',
        )) {
          addCandidatePath(row['path'] as String?);
          addCandidatePath(row['thumbnail_path'] as String?);
        }
      }

      if (existingTables.contains('message_part_rows')) {
        final cols = {
          for (final row in db.select('PRAGMA table_info("message_part_rows")'))
            row['name'] as String,
        };
        final kelivoUriRegex = RegExp('kelivo-file:///[^\\s"\'<>]+');
        final selectCols = <String>[
          if (cols.contains('uri')) 'uri',
          if (cols.contains('payload_json')) 'payload_json',
          if (cols.contains('text_content')) 'text_content',
        ];
        if (selectCols.isNotEmpty) {
          for (final row in db.select(
            'SELECT ${selectCols.join(", ")} FROM message_part_rows',
          )) {
            for (final col in selectCols) {
              final val = row[col];
              if (val is! String || val.isEmpty) continue;
              if (col == 'uri') {
                addCandidatePath(val);
              } else {
                for (final match in kelivoUriRegex.allMatches(val)) {
                  addCandidatePath(match.group(0));
                }
              }
            }
          }
        }
      }

      final convCount =
          (db.select('SELECT COUNT(*) AS c FROM conversation_rows').first['c']
                  as int?) ??
              0;
      final msgCount =
          (db.select('SELECT COUNT(*) AS c FROM message_rows').first['c']
                  as int?) ??
              0;

      return (
        conversationCount: convCount,
        messageCount: msgCount,
        referencedAssetPaths: referenced,
      );
    } finally {
      db.close();
    }
  }
}
