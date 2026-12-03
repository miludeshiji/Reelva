import 'dart:io';

import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/database/app_database.dart';
import '../../core/database/tables.dart';
import '../player/domain/playback_resource.dart';
import '../player/domain/strm_file.dart';
import '../sources/domain/source_models.dart';

class OfflineDownloadStore {
  OfflineDownloadStore(this.db);

  final AppDatabase db;
  late final Future<Directory> _support = getApplicationSupportDirectory();

  Future<Directory> get directory async =>
      Directory(p.join((await _support).path, 'offline_downloads'));

  Future<File> file(OfflineDownload item, {bool partial = false}) async {
    final original = p.extension(item.name).toLowerCase();
    final extension = RegExp(r'^\.[a-z0-9]{1,12}$').hasMatch(original)
        ? original
        : '';
    return File(
      p.join(
        (await directory).path,
        '${item.id}$extension${partial ? '.part' : ''}',
      ),
    );
  }

  Stream<List<OfflineDownload>> watch() => (db.select(
    db.offlineDownloads,
  )..orderBy([(row) => OrderingTerm.asc(row.id)])).watch();

  Future<OfflineDownload?> get(int id) => (db.select(
    db.offlineDownloads,
  )..where((row) => row.id.equals(id))).getSingleOrNull();

  Future<MediaEntryData?> libraryEntry(int id) async {
    final query = db.select(db.mediaFiles).join([
      innerJoin(
        db.mediaEntries,
        db.mediaFiles.entryId.equalsExp(db.mediaEntries.id),
      ),
    ])..where(db.mediaFiles.id.equals(id));
    return (await query.getSingleOrNull())?.readTable(db.mediaEntries);
  }

  Future<OfflineDownload?> completedFor(int fileId) async {
    final row = await db
        .customSelect(
          '''
      SELECT od.*
      FROM offline_downloads od
      JOIN media_files mf ON mf.id = od.file_id
      JOIN media_entries me ON me.id = mf.entry_id
      WHERE mf.id = ? AND od.parent_id IS NULL AND od.state = 'completed'
        AND od.source_id = me.source_id AND od.locator = me.external_entry_id
        AND od.catalog_size IS me.size AND od.catalog_modified_at IS me.modified_at
        AND od.catalog_etag IS me.etag
      ORDER BY od.id DESC LIMIT 1
      ''',
          variables: [Variable.withInt(fileId)],
        )
        .getSingleOrNull();
    return row == null ? null : db.offlineDownloads.map(row.data);
  }

  bool isCurrentVersion(OfflineDownload item, MediaEntryData? entry) =>
      entry != null &&
      item.sourceId == entry.sourceId &&
      item.locator == entry.externalEntryId &&
      item.catalogSize == entry.size &&
      item.catalogModifiedAt == entry.modifiedAt &&
      item.catalogEtag == entry.etag;

  Future<OfflineDownload?> restartForVersion(
    OfflineDownload item,
    MediaEntryData video,
  ) async {
    final count = await db.customUpdate(
      '''
      UPDATE offline_downloads
      SET catalog_size = ?, catalog_modified_at = ?, catalog_etag = ?,
          total_bytes = ?, downloaded_bytes = 0, content_identity = NULL
      WHERE id = ? AND state = 'running' AND NOT EXISTS (
        SELECT 1 FROM offline_downloads other
        WHERE other.id <> ? AND other.file_id = ? AND other.parent_id IS NULL
          AND other.source_id = ? AND other.locator = ?
          AND other.catalog_size IS ? AND other.catalog_modified_at IS ?
          AND other.catalog_etag IS ? AND other.state <> 'deleting'
      )
      ''',
      variables: [
        Variable<int>(video.size),
        Variable<int>(video.modifiedAt),
        Variable<String>(video.etag),
        Variable<int>(video.size),
        Variable<int>(item.id),
        Variable<int>(item.id),
        Variable<int>(item.fileId),
        Variable<int>(item.sourceId),
        Variable<String>(item.locator),
        Variable<int>(video.size),
        Variable<int>(video.modifiedAt),
        Variable<String>(video.etag),
      ],
      updates: {db.offlineDownloads},
    );
    return count == 0 ? null : get(item.id);
  }

  Future<int> enqueue(
    int fileId,
    MediaEntryData video,
    List<MediaEntry> subtitles,
  ) {
    if (isStrmFile(video.name)) {
      throw const MediaSourceException('STRM 文件仅支持在线播放');
    }
    return db.transaction(() async {
      final table = db.offlineDownloads;
      // 事务先写入，避免和 Android 后台连接的传输进度争用旧读快照。
      const match =
          "file_id = ? AND source_id = ? AND locator = ? AND catalog_size IS ? "
          "AND catalog_modified_at IS ? AND catalog_etag IS ? AND parent_id IS NULL AND state <> 'deleting'";
      final version = [
        Variable<int>(fileId),
        Variable<int>(video.sourceId),
        Variable<String>(video.externalEntryId),
        Variable<int>(video.size),
        Variable<int>(video.modifiedAt),
        Variable<String>(video.etag),
      ];
      await db.customInsert(
        '''
        INSERT INTO offline_downloads (file_id, source_id, locator, catalog_size,
          catalog_modified_at, catalog_etag, name, total_bytes, state)
        SELECT ?, ?, ?, ?, ?, ?, ?, ?, 'queued' WHERE NOT EXISTS (
          SELECT 1 FROM offline_downloads WHERE $match
        )
        ''',
        variables: [
          ...version,
          Variable<String>(video.name),
          Variable<int>(video.size),
          ...version,
        ],
        updates: {table},
      );
      final row = await db
          .customSelect(
            'SELECT id FROM offline_downloads WHERE $match ORDER BY id DESC LIMIT 1',
            variables: version,
          )
          .getSingle();
      final parentId = row.read<int>('id');
      await resume(parentId);
      final children = await _children(parentId);
      for (final subtitle in subtitles) {
        final existing = children
            .where(
              (item) =>
                  item.locator == subtitle.externalId &&
                  item.state != OfflineDownloadState.deleting,
            )
            .firstOrNull;
        if (existing != null) {
          await resume(existing.id);
          continue;
        }
        await db
            .into(table)
            .insert(
              OfflineDownloadsCompanion.insert(
                parentId: Value(parentId),
                sourceId: video.sourceId,
                fileId: fileId,
                locator: subtitle.externalId,
                name: subtitle.name,
                catalogSize: Value(subtitle.size),
                state: OfflineDownloadState.queued,
                totalBytes: Value(subtitle.size),
              ),
            );
      }
      return parentId;
    });
  }

  Future<List<OfflineDownload>> _children(int id) => (db.select(
    db.offlineDownloads,
  )..where((row) => row.parentId.equals(id))).get();

  Future<PlaybackResource?> resource(OfflineDownload item) async {
    if (isStrmFile(item.name)) return null;
    final path = await _publishedFile(item);
    if (path == null) return null;
    return PlaybackResource(
      uri: path.uri,
      displayName: item.name,
      fileName: item.name,
      libraryFileId: item.fileId,
      sourceId: item.sourceId,
      supportsRanges: true,
      isOffline: true,
      discoverSubtitles: () async {
        final subtitles = <PlaybackResource>[];
        for (final child in await _children(item.id)) {
          final subtitle = await _publishedFile(child);
          if (subtitle != null) {
            subtitles.add(
              PlaybackResource(uri: subtitle.uri, displayName: child.name),
            );
          }
        }
        return subtitles;
      },
    );
  }

  Future<File?> _publishedFile(OfflineDownload item) async {
    if (item.state != OfflineDownloadState.completed) return null;
    final path = await file(item);
    final stat = await path.stat();
    if (stat.type == FileSystemEntityType.file &&
        stat.size == item.totalBytes) {
      return path;
    }
    await _change(
      item.id,
      {OfflineDownloadState.completed},
      OfflineDownloadsCompanion(
        state: const Value(OfflineDownloadState.failed),
        downloadedBytes: Value(
          stat.type == FileSystemEntityType.file ? stat.size : 0,
        ),
        contentIdentity: const Value(null),
        error: const Value('本机副本已丢失或不完整，请重新下载'),
      ),
    );
    return null;
  }

  Future<void> verifyPublishedCopies() async {
    final completed =
        await (db.select(db.offlineDownloads)..where(
              (row) => row.state.equalsValue(OfflineDownloadState.completed),
            ))
            .get();
    for (final item in completed) {
      await _publishedFile(item);
    }
  }

  Future<void> recoverInterrupted() async {
    for (final (old, next) in [
      (OfflineDownloadState.running, OfflineDownloadState.queued),
      (OfflineDownloadState.pausing, OfflineDownloadState.paused),
    ]) {
      await (db.update(db.offlineDownloads)
            ..where((row) => row.state.equalsValue(old)))
          .write(OfflineDownloadsCompanion(state: Value(next)));
    }
  }

  Future<bool> hasWork({bool includeInterrupted = false}) async {
    final query = db.select(db.offlineDownloads)
      ..where(
        (row) => row.state.isInValues([
          OfflineDownloadState.queued,
          OfflineDownloadState.deleting,
          if (includeInterrupted) ...[
            OfflineDownloadState.running,
            OfflineDownloadState.pausing,
          ],
        ]),
      )
      ..limit(1);
    return await query.getSingleOrNull() != null;
  }

  Future<OfflineDownload?> claimNext() async {
    final table = db.offlineDownloads;
    final next =
        await (db.select(table)
              ..where(
                (row) => row.state.equalsValue(OfflineDownloadState.queued),
              )
              ..orderBy([(row) => OrderingTerm.asc(row.id)])
              ..limit(1))
            .getSingleOrNull();
    if (next == null) return null;
    final claimed = await _change(
      next.id,
      {OfflineDownloadState.queued},
      const OfflineDownloadsCompanion(
        state: Value(OfflineDownloadState.running),
        error: Value(null),
      ),
    );
    return claimed ? next : null;
  }

  Future<bool> progress(
    int id, {
    required int bytes,
    required int? total,
    required String? identity,
    bool duringPause = false,
  }) => _change(
    id,
    {
      OfflineDownloadState.running,
      if (duringPause) OfflineDownloadState.pausing,
    },
    OfflineDownloadsCompanion(
      downloadedBytes: Value(bytes),
      totalBytes: Value(total),
      contentIdentity: Value(identity),
    ),
  );

  Future<void> complete(int id) async {
    await _change(
      id,
      {OfflineDownloadState.running},
      const OfflineDownloadsCompanion(
        state: Value(OfflineDownloadState.completed),
      ),
    );
  }

  Future<void> fail(int id, String message) async {
    await _change(
      id,
      {OfflineDownloadState.running},
      OfflineDownloadsCompanion(
        state: const Value(OfflineDownloadState.failed),
        error: Value(message),
      ),
    );
  }

  Future<void> pause(int id) async {
    await _change(
      id,
      {OfflineDownloadState.queued},
      const OfflineDownloadsCompanion(
        state: Value(OfflineDownloadState.paused),
      ),
    );
    await _change(
      id,
      {OfflineDownloadState.running},
      const OfflineDownloadsCompanion(
        state: Value(OfflineDownloadState.pausing),
      ),
    );
  }

  Future<void> finishPause(int id) async {
    await _change(
      id,
      {OfflineDownloadState.pausing},
      const OfflineDownloadsCompanion(
        state: Value(OfflineDownloadState.paused),
      ),
    );
  }

  Future<void> resume(int id) async {
    await _change(
      id,
      {OfflineDownloadState.paused, OfflineDownloadState.failed},
      const OfflineDownloadsCompanion(
        state: Value(OfflineDownloadState.queued),
        error: Value(null),
      ),
    );
  }

  Future<bool> requestDeletion(int id) {
    const deleted = OfflineDownloadsCompanion(
      state: Value(OfflineDownloadState.deleting),
      error: Value(null),
    );
    Expression<bool> matches($OfflineDownloadsTable row) =>
        row.id.equals(id) | row.parentId.equals(id);
    return db.transaction(() async {
      final active =
          await (db.update(db.offlineDownloads)..where(
                (row) =>
                    matches(row) &
                    row.state.isInValues([
                      OfflineDownloadState.running,
                      OfflineDownloadState.pausing,
                      OfflineDownloadState.deleting,
                    ]),
              ))
              .write(deleted);
      await (db.update(db.offlineDownloads)..where(
            (row) =>
                matches(row) &
                row.state.equalsValue(OfflineDownloadState.deleting).not(),
          ))
          .write(deleted);
      return active != 0;
    });
  }

  Future<void> deletePending() async {
    final pending =
        await (db.select(db.offlineDownloads)..where(
              (row) => row.state.equalsValue(OfflineDownloadState.deleting),
            ))
            .get();
    final deletingIds = pending.map((item) => item.id).toSet();
    for (final item in pending) {
      if (!deletingIds.contains(item.parentId)) await deleteFiles(item.id);
    }
  }

  Future<void> deleteFiles(int id) async {
    final item = await get(id);
    if (item?.state != OfflineDownloadState.deleting) return;
    final rows = [item!, ...await _children(id)];
    try {
      for (final row in rows.reversed) {
        for (final partial in [true, false]) {
          final target = await file(row, partial: partial);
          try {
            await target.delete();
          } on FileSystemException {
            if (await target.exists()) rethrow;
          }
        }
        await (db.delete(
          db.offlineDownloads,
        )..where((value) => value.id.equals(row.id))).go();
      }
    } on FileSystemException {
      for (final row in rows) {
        await _change(
          row.id,
          {OfflineDownloadState.deleting},
          const OfflineDownloadsCompanion(
            state: Value(OfflineDownloadState.deleteFailed),
            error: Value('无法删除本机文件，请关闭正在使用该文件的程序后重试'),
          ),
        );
      }
    }
  }

  Future<bool> _change(
    int id,
    Set<OfflineDownloadState> states,
    OfflineDownloadsCompanion values,
  ) async =>
      await (db.update(db.offlineDownloads)
            ..where((row) => row.id.equals(id) & row.state.isInValues(states)))
          .write(values) !=
      0;
}
