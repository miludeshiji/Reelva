import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'tables.dart';

part 'app_database.g.dart';

@DriftDatabase(
  tables: [
    MediaSources,
    MediaEntries,
    MediaFiles,
    Works,
    Seasons,
    Episodes,
    MediaAssignments,
    PlaybackProgresses,
    ExternalIds,
    MetadataCaches,
    SyncState,
    SyncCursors,
    SyncLocalRegisters,
    SyncOutbox,
    SyncPending,
    OfflineDownloads,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase({QueryExecutor? executor})
    : super(
        executor ??
            driftDatabase(
              name: 'reelva',
              native: switch (kIsWeb ? null : defaultTargetPlatform) {
                TargetPlatform.windows => const DriftNativeOptions(
                  databaseDirectory: getApplicationSupportDirectory,
                ),
                TargetPlatform.android => DriftNativeOptions(
                  setup: (db) {
                    // 界面与下载服务各有一个 Flutter 引擎和数据库连接。
                    db.execute('PRAGMA busy_timeout = 5000');
                    db.execute('PRAGMA journal_mode = WAL');
                  },
                ),
                _ => null,
              },
            ),
      );

  @override
  int get schemaVersion => 6;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await m.createAll();

      // Invariant: seasons must belong to a series (type = 'series', rejecting null and movie)
      await customStatement('''
            CREATE TRIGGER trg_season_series_check
            BEFORE INSERT ON seasons
            WHEN EXISTS (SELECT 1 FROM works WHERE id = NEW.series_id AND (type IS NULL OR type != 'series'))
            BEGIN
              SELECT RAISE(ABORT, 'Season must belong to a series work');
            END;
          ''');
      await customStatement('''
            CREATE TRIGGER trg_season_series_check_update
            BEFORE UPDATE OF series_id ON seasons
            WHEN EXISTS (SELECT 1 FROM works WHERE id = NEW.series_id AND (type IS NULL OR type != 'series'))
            BEGIN
              SELECT RAISE(ABORT, 'Season must belong to a series work');
            END;
          ''');

      // Invariant: media_assignments work_id cannot point to a series (series-as-movie prevention)
      await customStatement('''
            CREATE TRIGGER trg_assignment_not_series_movie
            BEFORE INSERT ON media_assignments
            WHEN NEW.work_id IS NOT NULL AND EXISTS (SELECT 1 FROM works WHERE id = NEW.work_id AND type = 'series')
            BEGIN
              SELECT RAISE(ABORT, 'Cannot assign series work directly as movie');
            END;
          ''');
      await customStatement('''
            CREATE TRIGGER trg_assignment_not_series_movie_update
            BEFORE UPDATE OF work_id ON media_assignments
            WHEN NEW.work_id IS NOT NULL AND EXISTS (SELECT 1 FROM works WHERE id = NEW.work_id AND type = 'series')
            BEGIN
              SELECT RAISE(ABORT, 'Cannot assign series work directly as movie');
            END;
          ''');

      // Invariant: updating works.type must not violate existing season or assignment relationships
      await customStatement('''
            CREATE TRIGGER trg_work_type_update_seasons
            BEFORE UPDATE OF type ON works
            WHEN (NEW.type IS NULL OR NEW.type != 'series') AND EXISTS (SELECT 1 FROM seasons WHERE series_id = OLD.id)
            BEGIN
              SELECT RAISE(ABORT, 'Cannot change work type from series while seasons exist');
            END;
          ''');
      await customStatement('''
            CREATE TRIGGER trg_work_type_update_assignments
            BEFORE UPDATE OF type ON works
            WHEN NEW.type = 'series' AND EXISTS (SELECT 1 FROM media_assignments WHERE work_id = OLD.id)
            BEGIN
              SELECT RAISE(ABORT, 'Cannot change work type to series while movie assignments exist');
            END;
          ''');
    },
    onUpgrade: (m, from, to) async {
      if (from < 2) {
        await m.createTable(externalIds);
        await m.createTable(metadataCaches);
        await m.addColumn(mediaFiles, mediaFiles.candidateType);
        await m.addColumn(mediaFiles, mediaFiles.candidateSeasonNumber);
        await m.addColumn(mediaFiles, mediaFiles.candidateEpisodeNumber);
        await m.addColumn(mediaFiles, mediaFiles.candidateDetails);
      }
      if (from < 3) {
        await m.createTable(syncState);
        await m.createTable(syncCursors);
        await m.createTable(syncLocalRegisters);
        await m.createTable(syncOutbox);
        await m.createTable(syncPending);
      }
      if (from < 4) {
        await m.addColumn(works, works.posterLocator);
        await m.addColumn(works, works.backdropLocator);
        await m.addColumn(works, works.premiered);
        await m.addColumn(episodes, episodes.tmdbId);
      }
      if (from < 5) {
        await m.createTable(offlineDownloads);
        await m.createIndex(offlineDownloadsByFile);
      }
      if (from < 6) {
        // 保留媒体源 ID 及其索引，旧 WebDAV 账号在读取凭据时识别。
        await m.alterTable(
          TableMigration(
            mediaSources,
            newColumns: [mediaSources.webdavAccountKey],
          ),
        );
      }
    },
    beforeOpen: (details) async {
      await customStatement('PRAGMA foreign_keys = ON');
    },
  );
}
