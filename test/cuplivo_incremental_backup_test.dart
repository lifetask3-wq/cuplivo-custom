import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:Cuplivo/core/providers/update_provider.dart';
import 'package:Cuplivo/core/services/update/update_manifest.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'package:Cuplivo/core/services/backup/backup_archive_naming.dart';
import 'package:Cuplivo/core/services/backup/cuplivo_incremental_backup_logic.dart';
import 'package:Cuplivo/shared/utils/html_preview_sandbox.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Archive naming & timestamp precedence', () {
    test('builds OG full and incremental archive names parsed by BackupArchiveNaming', () {
      final ts = DateTime.utc(2026, 12, 23, 8, 15, 30, 123, 456);
      final ogName = CuplivoIncrementalBackupLogic.buildArchiveFileName(
        isOriginalFull: true,
        snapshotStartedAtUtc: ts,
      );
      final incName = CuplivoIncrementalBackupLogic.buildArchiveFileName(
        isOriginalFull: false,
        snapshotStartedAtUtc: ts,
      );

      expect(ogName, startsWith('cuplivo_backup_full_og_'));
      expect(ogName, endsWith('Z.zip'));
      expect(incName, startsWith('cuplivo_backup_inc_'));
      expect(incName, endsWith('Z.zip'));

      expect(BackupArchiveNaming.isArchiveName(ogName), isTrue);
      expect(BackupArchiveNaming.isArchiveName(incName), isTrue);
      expect(BackupArchiveNaming.timestampFromFileName(ogName)?.toUtc(), ts);
      expect(BackupArchiveNaming.timestampFromFileName(incName)?.toUtc(), ts);

      expect(
        CuplivoIncrementalBackupLogic.classifyBackupKind(ogName),
        CuplivoBackupKind.originalFull,
      );
      expect(
        CuplivoIncrementalBackupLogic.classifyBackupKind(incName),
        CuplivoBackupKind.incremental,
      );
      expect(
        CuplivoIncrementalBackupLogic.classifyBackupKind(
          'cuplivo_backup_2026-12-20T10-00-00.000Z.zip',
        ),
        CuplivoBackupKind.full,
      );
    });

    test('prefers embedded filename UTC timestamp over skewed server lastModified', () {
      final fileName = 'cuplivo_backup_inc_2026-12-20T10-00-00.000Z.zip';
      final skewedServerTime = DateTime.utc(2026, 12, 25, 0, 0, 0);
      final extracted = CuplivoIncrementalBackupLogic.extractBackupTimestampUtc(
        fileName,
        serverLastModified: skewedServerTime,
      );
      expect(extracted, DateTime.utc(2026, 12, 20, 10, 0, 0));
    });

    test('returns null for unparseable non-backup file with no server time', () {
      expect(
        CuplivoIncrementalBackupLogic.extractBackupTimestampUtc('notes.txt'),
        isNull,
      );
    });
  });

  group('Cleanup protection rules', () {
    test('protects BOTH newest backup and original/OG first full backup', () {
      final entries = [
        CuplivoRemoteBackupEntry(
          id: 'og',
          fileName: 'cuplivo_backup_full_og_2026-12-10T00-00-00.000Z.zip',
          kind: CuplivoBackupKind.originalFull,
          timestampUtc: DateTime.utc(2026, 12, 10),
        ),
        CuplivoRemoteBackupEntry(
          id: 'inc1',
          fileName: 'cuplivo_backup_inc_2026-12-15T00-00-00.000Z.zip',
          kind: CuplivoBackupKind.incremental,
          timestampUtc: DateTime.utc(2026, 12, 15),
        ),
        CuplivoRemoteBackupEntry(
          id: 'inc2',
          fileName: 'cuplivo_backup_inc_2026-12-20T00-00-00.000Z.zip',
          kind: CuplivoBackupKind.incremental,
          timestampUtc: DateTime.utc(2026, 12, 20),
        ),
      ];

      final protection =
          CuplivoIncrementalBackupLogic.identifyProtectedBackups(entries);
      expect(protection.newestId, 'inc2');
      expect(protection.originalFullId, 'og');
      expect(protection.protectedIds, equals({'inc2', 'og'}));
      expect(protection.protectedIds.contains('inc1'), isFalse);
    });
  });

  group('Auto-backup triggers', () {
    test('triggers on >= 5 messages OR >= 10 hours since last success', () {
      final last = DateTime.utc(2026, 12, 23, 0, 0, 0);
      expect(
        CuplivoIncrementalBackupLogic.shouldTriggerAutoBackup(
          messagesSinceLastBackup: 4,
          lastSuccessfulBackupUtc: last,
          nowUtc: DateTime.utc(2026, 12, 23, 9, 59, 59),
        ),
        isFalse,
      );
      expect(
        CuplivoIncrementalBackupLogic.shouldTriggerAutoBackup(
          messagesSinceLastBackup: 5,
          lastSuccessfulBackupUtc: last,
          nowUtc: DateTime.utc(2026, 12, 23, 1, 0, 0),
        ),
        isTrue,
      );
      expect(
        CuplivoIncrementalBackupLogic.shouldTriggerAutoBackup(
          messagesSinceLastBackup: 0,
          lastSuccessfulBackupUtc: last,
          nowUtc: DateTime.utc(2026, 12, 23, 10, 0, 0),
        ),
        isTrue,
      );
    });
  });

  group('Restore by date planner', () {
    test('selects backups on/after local date chronologically and skips untimestamped files', () {
      final localDate = DateTime(2026, 12, 15);
      final cutoffUtc = DateTime(2026, 12, 15).toUtc();

      final entries = [
        CuplivoRemoteBackupEntry(
          id: 'old',
          fileName: 'cuplivo_backup_full_og_2026-12-10T00-00-00.000Z.zip',
          kind: CuplivoBackupKind.originalFull,
          timestampUtc: cutoffUtc.subtract(const Duration(days: 5)),
        ),
        CuplivoRemoteBackupEntry(
          id: 'b2',
          fileName: 'cuplivo_backup_inc_2026-12-20T00-00-00.000Z.zip',
          kind: CuplivoBackupKind.incremental,
          timestampUtc: cutoffUtc.add(const Duration(days: 5)),
        ),
        CuplivoRemoteBackupEntry(
          id: 'b1',
          fileName: 'cuplivo_backup_inc_2026-12-16T00-00-00.000Z.zip',
          kind: CuplivoBackupKind.incremental,
          timestampUtc: cutoffUtc.add(const Duration(days: 1)),
        ),
        const CuplivoRemoteBackupEntry(
          id: 'junk',
          fileName: 'readme.txt',
          kind: CuplivoBackupKind.full,
          timestampUtc: null,
        ),
      ];

      final planned = CuplivoIncrementalBackupLogic.planRestoreByDate(
        entries,
        localDate,
      );
      expect(planned.cutoffUtc, cutoffUtc);
      expect(planned.plan.map((e) => e.id).toList(), equals(['b1', 'b2']));
    });
  });

  group('Secret stripping & SQLite pruning (Cuplivo schema)', () {
    test('strips secrets from exported settings.json while keeping structure intact', () {
      final rawSettings = <String, dynamic>{
        'theme_mode': 'dark',
        'environment_variables_v1': '{"OPENAI_API_KEY":"sk-secret"}',
        'global_proxy_password_v1': 'hunter2',
        'webdav_config_v1': '{"password":"wd"}',
        's3_config_v1': '{"secretAccessKey":"s3sec"}',
        'providers_v1': jsonEncode([
          {
            'id': 'openai',
            'name': 'OpenAI',
            'apiKey': 'sk-12345',
            'apiKeys': ['sk-a', 'sk-b'],
            'customHeaders': {'Authorization': 'Bearer xyz'},
          },
        ]),
        'mcp_servers_v1': jsonEncode([
          {
            'id': 'mcp1',
            'name': 'MyMCP',
            'env': {'SECRET_TOKEN': 'tok-1'},
            'headers': {'X-Api-Key': 'key-1'},
          },
        ]),
      };

      final cleaned =
          CuplivoIncrementalBackupLogic.stripSecretsFromExportedSettings(
            rawSettings,
          );
      expect(cleaned['theme_mode'], 'dark');
      expect(cleaned.containsKey('environment_variables_v1'), isFalse);
      expect(cleaned.containsKey('global_proxy_password_v1'), isFalse);
      expect(cleaned.containsKey('webdav_config_v1'), isFalse);
      expect(cleaned.containsKey('s3_config_v1'), isFalse);

      final providers = jsonDecode(cleaned['providers_v1'] as String) as List;
      expect(providers.first['name'], 'OpenAI');
      expect(providers.first['apiKey'], '');
      expect(providers.first['apiKeys'], isEmpty);
      expect(providers.first['customHeaders'], isEmpty);

      final mcps = jsonDecode(cleaned['mcp_servers_v1'] as String) as List;
      expect(mcps.first['name'], 'MyMCP');
      expect(mcps.first['env'], isEmpty);
      expect(mcps.first['headers'], isEmpty);
    });

    test('prunes SQLite snapshot by time, strips DB secrets, and preserves older referenced assets', () {
      final tmpDir = Directory.systemTemp.createTempSync('cuplivo_inc_test_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final dbFile = File('${tmpDir.path}/snap.db');
      final db = sqlite.sqlite3.open(dbFile.path);
      try {
        db.execute('PRAGMA foreign_keys = ON;');
        db.execute('''
          CREATE TABLE conversation_rows (
            id TEXT PRIMARY KEY,
            created_at INTEGER NOT NULL,
            updated_at INTEGER NOT NULL
          );
        ''');
        db.execute('''
          CREATE TABLE message_rows (
            id TEXT PRIMARY KEY,
            conversation_id TEXT NOT NULL REFERENCES conversation_rows(id) ON DELETE CASCADE,
            timestamp INTEGER NOT NULL,
            updated_at INTEGER
          );
        ''');
        db.execute('''
          CREATE TABLE asset_rows (
            id TEXT PRIMARY KEY,
            path TEXT NOT NULL,
            thumbnail_path TEXT,
            created_at INTEGER NOT NULL,
            last_referenced_at INTEGER NOT NULL
          );
        ''');
        db.execute('''
          CREATE TABLE message_asset_rows (
            conversation_id TEXT NOT NULL,
            revision_id TEXT NOT NULL REFERENCES message_rows(id) ON DELETE CASCADE,
            asset_id TEXT NOT NULL REFERENCES asset_rows(id) ON DELETE CASCADE,
            kind TEXT NOT NULL,
            PRIMARY KEY (revision_id, asset_id, kind)
          );
        ''');
        db.execute('''
          CREATE TABLE provider_rows (id TEXT PRIMARY KEY, payload TEXT NOT NULL);
        ''');
        db.execute('''
          CREATE TABLE preference_rows (key TEXT PRIMARY KEY, value TEXT);
        ''');

        final oldUs = DateTime.utc(2026, 12, 10).microsecondsSinceEpoch;
        final newUs = DateTime.utc(2026, 12, 20).microsecondsSinceEpoch;

        // Old conversation + old message + old unreferenced asset
        db.execute('INSERT INTO conversation_rows VALUES (?, ?, ?)', ['c_old', oldUs, oldUs]);
        db.execute('INSERT INTO message_rows VALUES (?, ?, ?, ?)', ['m_old', 'c_old', oldUs, null]);
        db.execute('INSERT INTO asset_rows VALUES (?, ?, ?, ?, ?)', ['a_old_unref', 'upload/old.png', null, oldUs, oldUs]);
        db.execute('INSERT INTO message_asset_rows VALUES (?, ?, ?, ?)', ['c_old', 'm_old', 'a_old_unref', 'image']);

        // New conversation + new message referencing an OLDER asset (a_old_reused)!
        db.execute('INSERT INTO conversation_rows VALUES (?, ?, ?)', ['c_new', oldUs, newUs]);
        db.execute('INSERT INTO message_rows VALUES (?, ?, ?, ?)', ['m_new', 'c_new', newUs, null]);
        db.execute('INSERT INTO asset_rows VALUES (?, ?, ?, ?, ?)', ['a_old_reused', 'upload/reused.png', 'images/thumb.png', oldUs, oldUs]);
        db.execute('INSERT INTO message_asset_rows VALUES (?, ?, ?, ?)', ['c_new', 'm_new', 'a_old_reused', 'image']);

        // Secret provider row & preference row
        db.execute('INSERT INTO provider_rows VALUES (?, ?)', [
          'p1',
          jsonEncode({'id': 'p1', 'name': 'OpenAI', 'apiKey': 'sk-live-secret'}),
        ]);
        db.execute('INSERT INTO preference_rows VALUES (?, ?)', [
          'environment_variables_v1',
          '{"SECRET":"123"}',
        ]);
      } finally {
        db.close();
      }

      CuplivoIncrementalBackupLogic.stripSecretsFromBackupDatabase(dbFile);
      final pruned = CuplivoIncrementalBackupLogic.pruneSnapshotDatabaseByTime(
        dbFile,
        cutoffUtc: DateTime.utc(2026, 12, 15),
        strictlyAfter: true,
      );

      expect(pruned.conversationCount, 1);
      expect(pruned.messageCount, 1);
      expect(pruned.referencedAssetPaths, contains('upload/reused.png'));
      expect(pruned.referencedAssetPaths, contains('images/thumb.png'));
      expect(pruned.referencedAssetPaths, isNot(contains('upload/old.png')));

      final checkDb = sqlite.sqlite3.open(dbFile.path);
      try {
        final pRow = checkDb.select("SELECT payload FROM provider_rows WHERE id = 'p1'").first;
        final decoded = jsonDecode(pRow['payload'] as String) as Map<String, dynamic>;
        expect(decoded['apiKey'], '');
        expect(
          checkDb.select("SELECT * FROM preference_rows WHERE key = 'environment_variables_v1'"),
          isEmpty,
        );
      } finally {
        checkDb.close();
      }
    });
  });

  group('HTML preview sandbox & P2P pause persistence', () {
    test('allows only about:blank and injects strict CSP', () {
      expect(HtmlPreviewSandbox.isAllowedNavigationUrl('about:blank'), isTrue);
      expect(HtmlPreviewSandbox.isAllowedNavigationUrl('about:blank#top'), isTrue);
      expect(HtmlPreviewSandbox.isAllowedNavigationUrl('https://example.com'), isFalse);
      expect(HtmlPreviewSandbox.isAllowedNavigationUrl('http://example.com'), isFalse);
      expect(HtmlPreviewSandbox.isAllowedNavigationUrl('file:///etc/passwd'), isFalse);
      expect(HtmlPreviewSandbox.isAllowedNavigationUrl('intent://foo'), isFalse);
      expect(HtmlPreviewSandbox.isAllowedNavigationUrl('content://media/1'), isFalse);
      expect(HtmlPreviewSandbox.isAllowedNavigationUrl('javascript:alert(1)'), isFalse);
      expect(HtmlPreviewSandbox.isAllowedNavigationUrl('data:text/html,hi'), isFalse);

      final wrapped = HtmlPreviewSandbox.applyStrictCsp('<html><head></head><body>Hi</body></html>');
      expect(wrapped, contains('Content-Security-Policy'));
      expect(wrapped, contains("default-src 'none'"));
      expect(wrapped, contains("form-action 'none'"));
      expect(wrapped, contains("base-uri 'none'"));
    });

    test('applyStrictCsp ignores <head> and <html> tags hidden inside HTML comments', () {
      const commentTrapWithRealHead =
          '<!-- <head> --><html><head><title>T</title></head><body>Hi</body></html>';
      final fixedWithRealHead =
          HtmlPreviewSandbox.applyStrictCsp(commentTrapWithRealHead);
      // Must NOT inject inside the comment; CSP meta must appear after the real <head>.
      expect(fixedWithRealHead, startsWith('<!-- <head> --><html><head>\n<meta http-equiv="Content-Security-Policy"'));
      expect(fixedWithRealHead, contains("form-action 'none'"));
      expect(fixedWithRealHead, contains("base-uri 'none'"));

      const commentTrapFragment = '<!-- <head> --><body>Hi</body>';
      final fixedFragment = HtmlPreviewSandbox.applyStrictCsp(commentTrapFragment);
      expect(fixedFragment, startsWith('<meta http-equiv="Content-Security-Policy"'));
      expect(fixedFragment.indexOf('Content-Security-Policy'), lessThan(fixedFragment.indexOf('<!--')));

      const doctypeCommentTrap = '<!DOCTYPE html><!-- <head> --><p>Hi</p>';
      final fixedDoctype = HtmlPreviewSandbox.applyStrictCsp(doctypeCommentTrap);
      expect(fixedDoctype, startsWith('<!DOCTYPE html>\n<meta http-equiv="Content-Security-Policy"'));
      expect(fixedDoctype.indexOf('Content-Security-Policy'), lessThan(fixedDoctype.indexOf('<!--')));
    });

    test('scrubs provider_configs_v1 and global_proxy_username_v1 from settings.json', () {
      final exported = <String, dynamic>{
        'provider_configs_v1': jsonEncode({
          'openai': {
            'id': 'openai',
            'name': 'OpenAI',
            'apiKey': 'sk-live-12345',
            'apiKeys': ['sk-a', 'sk-b'],
            'oauthCredentials': {'accessToken': 'tok-xyz', 'refreshToken': 'ref-xyz'},
            'customHeaders': {'Authorization': 'Bearer secret'},
            'baseUrl': 'https://api.openai.com/v1',
          },
        }),
        'global_proxy_username_v1': 'proxy-user',
        'global_proxy_password_v1': 'proxy-pass',
        'theme_mode': 'dark',
      };

      final cleaned = CuplivoIncrementalBackupLogic.stripSecretsFromExportedSettings(exported);
      expect(cleaned.containsKey('global_proxy_username_v1'), isFalse);
      expect(cleaned.containsKey('global_proxy_password_v1'), isFalse);
      expect(cleaned['theme_mode'], 'dark');

      final providers = jsonDecode(cleaned['provider_configs_v1'] as String) as Map<String, dynamic>;
      final openai = providers['openai'] as Map<String, dynamic>;
      expect(openai['apiKey'], '');
      expect(openai['apiKeys'], isEmpty);
      expect(openai['oauthCredentials'], isEmpty);
      expect(openai['customHeaders'], isEmpty);
      expect(openai['baseUrl'], 'https://api.openai.com/v1');
    });

    test('scrubs provider_rows using Cuplivo provider_key primary key (no id column)', () {
      final tmpDir = Directory.systemTemp.createTempSync('cuplivo_provider_pk_test_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final dbFile = File('${tmpDir.path}/database.sqlite');

      final db = sqlite.sqlite3.open(dbFile.path);
      try {
        db.execute('''
          CREATE TABLE provider_rows (
            provider_key TEXT PRIMARY KEY,
            sort_order INTEGER NOT NULL,
            payload TEXT NOT NULL
          );
        ''');
        db.execute('''
          CREATE TABLE preference_rows (
            key TEXT PRIMARY KEY,
            value TEXT
          );
        ''');
        db.execute('INSERT INTO provider_rows VALUES (?, ?, ?)', [
          'openai',
          0,
          jsonEncode({
            'id': 'openai',
            'name': 'OpenAI',
            'apiKey': 'sk-live-db-secret',
            'oauthCredentials': {'accessToken': 'tok-db'},
            'customHeaders': {'X-Api-Key': 'hdr-secret'},
            'baseUrl': 'https://api.openai.com/v1',
          }),
        ]);
        db.execute('INSERT INTO preference_rows VALUES (?, ?)', [
          'global_proxy_username_v1',
          'alice',
        ]);
        db.execute('INSERT INTO preference_rows VALUES (?, ?)', [
          'global_proxy_password_v1',
          's3cr3t',
        ]);
      } finally {
        db.close();
      }

      CuplivoIncrementalBackupLogic.stripSecretsFromBackupDatabase(dbFile);

      final checkDb = sqlite.sqlite3.open(dbFile.path);
      try {
        final row = checkDb
            .select("SELECT payload FROM provider_rows WHERE provider_key = 'openai'")
            .first;
        final payload = jsonDecode(row['payload'] as String) as Map<String, dynamic>;
        expect(payload['apiKey'], '');
        expect(payload['oauthCredentials'], isEmpty);
        expect(payload['customHeaders'], isEmpty);
        expect(payload['baseUrl'], 'https://api.openai.com/v1');
        expect(
          checkDb.select(
            "SELECT * FROM preference_rows WHERE key IN ('global_proxy_username_v1', 'global_proxy_password_v1')",
          ),
          isEmpty,
        );
      } finally {
        checkDb.close();
      }
    });

    test('prunes old messages even when generation_run_rows references them (no ON DELETE CASCADE)', () {
      final tmp = Directory.systemTemp.createTempSync('cuplivo_fk_prune_test_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final dbFile = File('${tmp.path}/snapshot.db');
      final t1 = DateTime.utc(2026, 12, 22, 10, 0).microsecondsSinceEpoch;
      final t2 = DateTime.utc(2026, 12, 23, 10, 0).microsecondsSinceEpoch;
      final db = sqlite.sqlite3.open(dbFile.path);
      try {
        db.execute('PRAGMA foreign_keys = ON;');
        db.execute('''
          CREATE TABLE conversation_rows (
            id TEXT PRIMARY KEY,
            created_at INTEGER NOT NULL,
            updated_at INTEGER NOT NULL
          );
          CREATE TABLE message_rows (
            id TEXT PRIMARY KEY,
            conversation_id TEXT NOT NULL REFERENCES conversation_rows(id) ON DELETE CASCADE,
            timestamp INTEGER NOT NULL,
            updated_at INTEGER NULL
          );
          CREATE TABLE generation_run_rows (
            id TEXT PRIMARY KEY,
            conversation_id TEXT NOT NULL REFERENCES conversation_rows(id) ON DELETE CASCADE,
            target_revision_id TEXT NOT NULL,
            FOREIGN KEY (target_revision_id) REFERENCES message_rows(id) DEFERRABLE INITIALLY DEFERRED
          );
        ''');
        db.execute('INSERT INTO conversation_rows VALUES (?, ?, ?)', ['c1', t1, t2]);
        db.execute('INSERT INTO message_rows VALUES (?, ?, ?, ?)', ['m1', 'c1', t1, t1]);
        db.execute('INSERT INTO message_rows VALUES (?, ?, ?, ?)', ['m2', 'c1', t2, t2]);
        db.execute('INSERT INTO generation_run_rows VALUES (?, ?, ?)', ['g1', 'c1', 'm1']);
        db.execute('INSERT INTO generation_run_rows VALUES (?, ?, ?)', ['g2', 'c1', 'm2']);
      } finally {
        db.close();
      }

      final res = CuplivoIncrementalBackupLogic.pruneSnapshotDatabaseByTime(
        dbFile,
        cutoffUtc: DateTime.utc(2026, 12, 22, 12, 0),
        strictlyAfter: true,
      );
      expect(res.conversationCount, 1);
      expect(res.messageCount, 1);

      final check = sqlite.sqlite3.open(dbFile.path);
      try {
        expect(check.select('SELECT id FROM message_rows').map((r) => r['id']), ['m2']);
        expect(check.select('SELECT id FROM generation_run_rows').map((r) => r['id']), ['g2']);
      } finally {
        check.close();
      }
    });

    test('persists P2P sync pause flag strictly in SharedPreferences', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(CuplivoBackupLocalKeys.p2pSyncPausedAfterRestore, true);
      expect(
        prefs.getBool(CuplivoBackupLocalKeys.p2pSyncPausedAfterRestore),
        isTrue,
      );
    });

    test('hard 9.6 GB server backup limit allows under and exact 9.6 GB', () {
      expect(CuplivoIncrementalBackupLogic.maxServerBackupBytes, 9600000000);

      final under = CuplivoIncrementalBackupLogic.checkServerStorageLimit(
        existingTotalBytes: 500000000,
        newBackupBytes: 25000000,
      );
      expect(under.allowed, isTrue);
      expect(under.projectedTotalBytes, 525000000);
      expect(under.errorMessage, isNull);

      final exact = CuplivoIncrementalBackupLogic.checkServerStorageLimit(
        existingTotalBytes: 9500000000,
        newBackupBytes: 100000000,
      );
      expect(exact.allowed, isTrue);
      expect(exact.projectedTotalBytes, 9600000000);
      expect(exact.errorMessage, isNull);
    });

    test('hard 9.6 GB server backup limit blocks 1 byte over 9.6 GB with clear message', () {
      final overByOne = CuplivoIncrementalBackupLogic.checkServerStorageLimit(
        existingTotalBytes: 9600000000,
        newBackupBytes: 1,
      );
      expect(overByOne.allowed, isFalse);
      expect(overByOne.projectedTotalBytes, 9600000001);
      expect(overByOne.errorMessage, isNotNull);
      expect(overByOne.errorMessage, contains('9.6 GB'));
      expect(overByOne.errorMessage, contains('Cleanup Backups'));
    });

    test('hard 9.6 GB server backup limit sums multiple remote files defensively and blocks overflow', () {
      final existingTotal = CuplivoIncrementalBackupLogic.sumBackupSizesBytes([
        3200000000,
        null,
        -500,
        3200000000,
        3100000000,
      ]);
      expect(existingTotal, 9500000000);

      final blocked = CuplivoIncrementalBackupLogic.checkServerStorageLimit(
        existingTotalBytes: existingTotal,
        newBackupBytes: 200000000,
      );
      expect(blocked.allowed, isFalse);
      expect(blocked.projectedTotalBytes, 9700000000);
      expect(blocked.errorMessage, contains('9.70 GB'));
      expect(blocked.errorMessage, contains('9.6 GB'));
      expect(blocked.errorMessage, contains('Cleanup Backups'));
    });

    test('official in-app update prompt and checks are disabled', () async {
      PackageInfo.setMockInitialValues(
        appName: 'Cuplivo',
        packageName: 'com.cuplivo.cuplivo',
        version: '6.5.0',
        buildNumber: '20',
        buildSignature: '',
      );
      SharedPreferences.setMockInitialValues({
        'cuplivo_update_release': '{"release":{"version":"9.9.9"},"from":"6.5.0","total":100,"name":"a.apk"}',
      });
      final provider = UpdateProvider(
        detectPlatform: () async => const UpdatePlatform(UpdateTarget.releasePage),
      );
      expect(UpdateProvider.officialUpdatesDisabled, isTrue);
      expect(provider.visible, isFalse);
      await provider.checkForUpdates(manual: true);
      expect(provider.visible, isFalse);
      expect(provider.release, isNull);
      expect(provider.phase, UpdatePhase.idle);
      expect(provider.check, UpdateCheck.idle);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('cuplivo_update_release'), isNull);
    });
  });
}
