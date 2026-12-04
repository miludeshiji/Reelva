import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../core/logging/app_logger.dart';
import '../../../core/database/app_database.dart';
import '../../downloads/offline_download_providers.dart';
import '../../library/domain/library_work.dart';
import '../../player/domain/playback_playlist_entry.dart';
import '../../player/domain/playback_resource.dart';
import '../../player/domain/strm_file.dart';
import '../../player/infrastructure/strm_playback.dart';
import '../domain/media_sidecar_adapter.dart';
import '../domain/media_source_adapter.dart';
import '../domain/source_models.dart';
import '../domain/openlist_models.dart';
import '../infrastructure/openlist_service.dart';
import '../infrastructure/openlist_source_adapter.dart';
import '../infrastructure/remote_credentials_store.dart';
import 'source_providers.dart';
import 'source_subtitles.dart';
import '../../metadata/application/nfo_providers.dart';
import '../../metadata/application/nfo_service.dart';

typedef _CloudDirectoryRead = ({
  List<MediaEntry> entries,
  (Object, StackTrace)? failure,
});

/// 媒体源应用层控制器
///
/// 管理源的增删改、重新授权、增量扫描、取消扫描与播放资源解析。
/// 状态为每个媒体源对应的实时扫描进度 `Map<int, ScanProgress>`。
class SourceController extends Notifier<Map<int, ScanProgress>> {
  static const _maxCloudDirectoryReads = 4;

  final Map<int, Future<void>> _activeScans = {};
  final Map<int, bool> _cancellations = {};
  final _cloudReadWaiters = Queue<({int sourceId, Completer<bool> granted})>();
  int _activeCloudDirectoryReads = 0;
  bool _disposed = false;

  @override
  Map<int, ScanProgress> build() {
    ref.onDispose(() {
      _disposed = true;
      for (final id in _cancellations.keys) {
        _cancellations[id] = true;
        _cancelWaitingCloudReads(id);
      }
    });
    return const <int, ScanProgress>{};
  }

  void _safeSetState(
    Map<int, ScanProgress> Function(Map<int, ScanProgress> current) updater,
  ) {
    if (!_disposed && ref.mounted) {
      state = updater(state);
    }
  }

  /// 添加媒体源目录
  ///
  /// 根据运行平台自动选择 Windows 本地适配器或 Android SAF 适配器；
  /// 用户取消选择则返回 null；选择成功后持久化源、触发初次扫描并返回媒体源。
  Future<MediaSourceConfig?> addDirectory({
    String? name,
    List<String> extensions = defaultVideoExtensions,
    List<String> excludedDirectories = defaultExcludedDirectories,
    bool scanAfterAdd = true,
  }) async {
    final platform =
        ref.read(platformOverrideProvider) ?? defaultTargetPlatform;
    final kind = platform == TargetPlatform.android ? 'androidSaf' : 'local';

    final adapters = ref.read(sourceAdaptersProvider);
    final adapter = adapters[kind];
    if (adapter == null) {
      throw MediaSourceException(
        '当前平台不支持添加目录媒体源: $kind',
        code: 'unsupported_platform',
      );
    }

    final selection = await adapter.pickDirectory();
    if (selection == null) {
      return null;
    }

    final displayName = name != null && name.trim().isNotEmpty
        ? name.trim()
        : selection.name;
    final repo = ref.read(mediaLibraryRepositoryProvider);
    final source = await repo.upsertSource(
      kind: selection.kind,
      rootLocator: selection.rootLocator,
      name: displayName,
      extensions: extensions,
      excludedDirectories: excludedDirectories,
    );

    if (scanAfterAdd) unawaited(refreshSource(source.id));
    return source;
  }

  /// 添加或更新远程媒体源（WebDAV / SMB）
  ///
  /// - 校验并清洗根目录定位符（移除嵌入的凭据与 query 参数）；
  /// - WebDAV 按根目录和账号区分，重复添加同一账号时更新原配置；
  /// - 若当前媒体源正在扫描，先取消并等待其优雅退出，再更新凭据；
  /// - 添加或更新完成后触发初次扫描。
  Future<MediaSourceConfig> addRemoteSource({
    required String kind,
    required String rootUrl,
    String? name,
    RemoteCredentials credentials = const RemoteCredentials(),
    List<String> extensions = defaultVideoExtensions,
    List<String> excludedDirectories = defaultExcludedDirectories,
  }) async {
    final sanitizedRoot = sanitizeAndValidateRootLocator(
      kind: kind,
      rawInput: rootUrl,
    );

    final displayName = name != null && name.trim().isNotEmpty
        ? name.trim()
        : _defaultNameForLocator(kind, sanitizedRoot);

    final repo = ref.read(mediaLibraryRepositoryProvider);
    final credStore = ref.read(remoteCredentialsStoreProvider);
    final accountKey = kind == 'webdav'
        ? webdavAccountKeyFor(sanitizedRoot, credentials.username)
        : '';
    Future<MediaSourceConfig?> findExisting() => kind == 'webdav'
        ? repo.findWebdavSource(sanitizedRoot, accountKey, credStore)
        : repo.findSourceByRoot(kind, sanitizedRoot);

    final existing = await findExisting();
    if (existing != null) {
      cancelScan(existing.id);
      final inFlight = _activeScans[existing.id];
      if (inFlight != null) {
        try {
          await inFlight;
        } catch (_) {}
      }
    }

    final saved = await repo.db.transaction(() async {
      final current = await findExisting();
      final previousRef = current?.credentialRef;
      final credRef = credentials.isAnonymous
          ? null
          : previousRef ?? RemoteCredentialsStore.generateReference(kind);
      final source = await repo.upsertSource(
        kind: kind,
        rootLocator: sanitizedRoot,
        name: displayName,
        webdavAccountKey: accountKey,
        existingSourceId: current?.id,
        credentialRef: credRef,
        clearCredentialRef: credRef == null,
        extensions: extensions,
        excludedDirectories: excludedDirectories,
      );
      if (credRef != null) {
        await credStore.write(credRef, credentials);
      } else if (previousRef != null) {
        await credStore.delete(previousRef);
      }
      return source;
    });
    unawaited(refreshSource(saved.id));
    return saved;
  }

  Future<MediaSourceConfig> addOpenListSource({
    required String accountId,
    required String directory,
    String? name,
    List<String> extensions = defaultVideoExtensions,
    List<String> excludedDirectories = defaultExcludedDirectories,
  }) async {
    final service = ref.read(openListServiceProvider);
    final credentials = await service.readAccount(accountId);
    final root = buildOpenListRoot(accountId, directory);
    final repo = ref.read(mediaLibraryRepositoryProvider);
    final existing = await repo.findSourceByRoot('openlist', root);
    if (existing != null) {
      cancelScan(existing.id);
      await _activeScans[existing.id];
    }
    final source = await repo.upsertSource(
      kind: 'openlist',
      rootLocator: root,
      name: name?.trim().isNotEmpty == true
          ? name!.trim()
          : '${openListDrivers[credentials.openListDriver]}${directory == '/' ? '' : ' · ${p.posix.basename(normalizeOpenListPath(directory))}'}',
      credentialRef: OpenListService.credentialReference(accountId),
      extensions: extensions,
      excludedDirectories: excludedDirectories,
    );
    unawaited(refreshSource(source.id));
    return source;
  }

  Future<void> reauthorizeOpenListSource(
    int id,
    Map<String, dynamic> addition,
  ) async {
    final repo = ref.read(mediaLibraryRepositoryProvider);
    final source = await repo.getSource(id);
    if (source.kind != 'openlist') {
      throw const MediaSourceException('媒体源类型无效', code: 'unsupported_kind');
    }
    final root = OpenListRoot.parse(source.rootLocator);
    cancelScan(id);
    final scan = _activeScans[id];
    if (scan != null) await scan;
    final service = ref.read(openListServiceProvider);
    final current = await service.readAccount(root.accountId);
    await service.saveAccount(
      accountId: root.accountId,
      driver: current.openListDriver!,
      name: source.name,
      addition: addition,
    );
    await repo.updateSourceCredentials(
      id,
      OpenListService.credentialReference(root.accountId),
    );
    unawaited(refreshSource(id));
  }

  /// 更新已有媒体源的安全凭据
  ///
  /// - 保持原有根目录不变；
  /// - 若当前正在扫描，先取消并等待其优雅退出；
  /// - 密码与 Token 等机密更新至安全存储，失败时抛出安全异常；
  /// - 匿名凭据将清理已有的安全存储项，避免孤儿引用。
  Future<void> updateCredentials(int id, RemoteCredentials credentials) async {
    cancelScan(id);
    final inFlight = _activeScans[id];
    if (inFlight != null) {
      try {
        await inFlight;
      } catch (_) {}
    }

    final repo = ref.read(mediaLibraryRepositoryProvider);
    final credStore = ref.read(remoteCredentialsStoreProvider);
    await repo.db.transaction(() async {
      final source = await repo.getSource(id);
      String? accountKey;
      if (source.kind == 'webdav') {
        accountKey = webdavAccountKeyFor(
          source.rootLocator,
          credentials.username,
        );
        final existing = await repo.findWebdavSource(
          source.rootLocator,
          accountKey,
          credStore,
        );
        if (existing != null && existing.id != id) {
          throw const MediaSourceException('此地址下已有该 WebDAV 账号的媒体源');
        }
      }
      final previousRef = source.credentialRef;
      final credRef = credentials.isAnonymous
          ? null
          : previousRef ??
                RemoteCredentialsStore.generateReference(source.kind);
      if (previousRef != credRef || accountKey != null) {
        await repo.updateSourceCredentials(
          id,
          credRef,
          webdavAccountKey: accountKey,
        );
      }
      if (credRef != null) {
        await credStore.write(credRef, credentials);
      } else if (previousRef != null) {
        await credStore.delete(previousRef);
      }
    });
  }

  /// 触发指定媒体源的增量刷新/重新扫描
  ///
  /// - 单飞机制：同一媒体源并发刷新直接复用正在进行的扫描；
  /// - 异步广度优先遍历子目录，跳过隐藏项、排除目录与已访问目录，防止死循环；
  /// - 批量（~100）提交数据库事务并节流更新进度，避免单文件频繁通知重建；
  /// - 关键异步操作之间及 finishScan 前严格检测取消标志；
  /// - 云端目录完整返回后才合并结果，失败子目录保留上次索引。
  Future<void> refreshSource(int id) =>
      _refreshSource(id, SourceRefreshMode.normal);

  Future<void> deepRefreshSource(int id) =>
      _refreshSource(id, SourceRefreshMode.deep);

  Future<void> retryDirectory(int id, String directoryId) =>
      _refreshSource(id, SourceRefreshMode.normal, directoryId: directoryId);

  Future<void> refreshCloudSources(
    Iterable<MediaSourceConfig> sources,
    SourceRefreshMode mode,
  ) async {
    for (final source in sources) {
      if (_disposed || !ref.mounted) return;
      if (source.enabled && source.isCloudSource) {
        await _refreshSource(source.id, mode);
      }
    }
  }

  Future<void> _refreshSource(
    int id,
    SourceRefreshMode mode, {
    String? directoryId,
  }) {
    final inFlight = _activeScans[id];
    if (inFlight != null) {
      return inFlight;
    }

    _cancellations[id] = false;
    final future = _executeScan(id, mode, directoryId);
    _activeScans[id] = future;
    future.whenComplete(() {
      _activeScans.remove(id);
      _cancellations.remove(id);
    });
    return future;
  }

  /// 取消正在进行的媒体源扫描
  ///
  /// 仅中断目录遍历与批次写入，不会撤销操作系统已授予的目录访问权限。
  void cancelScan(int id) {
    _cancellations[id] = true;
    _cancelWaitingCloudReads(id);
    final cloud = ref.read(sourceAdaptersProvider)['openlist'];
    if (cloud is OpenListSourceAdapter) {
      unawaited(
        cloud.cancelListings(id).catchError((Object error, StackTrace stack) {
          AppLogger.instance.error('取消网盘扫描失败', error: error, stackTrace: stack);
        }),
      );
    }
    _safeSetState((s) {
      final current = s[id];
      if (current == null) return s;
      return {...s, id: current.copyWith(cancelled: true)};
    });
  }

  /// 重命名媒体源
  Future<void> renameSource(int id, String name) async {
    final repo = ref.read(mediaLibraryRepositoryProvider);
    await repo.renameSource(id, name);
  }

  /// 移除媒体源（软失效）
  ///
  /// 若有正在运行的扫描任务，先行取消并等待其优雅退出；随后软停用该源，
  /// 物理文件不受影响，影视库历史与观看进度予以保留。
  Future<void> removeSource(int id) async {
    cancelScan(id);
    final inFlight = _activeScans[id];
    if (inFlight != null) {
      try {
        await inFlight;
      } catch (_) {}
    }

    final repo = ref.read(mediaLibraryRepositoryProvider);
    final credStore = ref.read(remoteCredentialsStoreProvider);
    final source = await repo.getSource(id);

    if (source.kind == 'openlist') {
      await repo.disableSource(id);
      try {
        await ref
            .read(openListServiceProvider)
            .deleteAccount(OpenListRoot.parse(source.rootLocator).accountId);
      } catch (_) {
        await repo.upsertSource(
          kind: source.kind,
          rootLocator: source.rootLocator,
          name: source.name,
          credentialRef: source.credentialRef,
          extensions: source.extensions,
          excludedDirectories: source.excludedDirectories,
        );
        rethrow;
      }
      await repo.updateSourceCredentials(id, null);
    } else {
      await repo.db.transaction(() async {
        final current = await repo.getSource(id);
        await repo.disableSource(id);
        if (current.credentialRef case final credentialRef?) {
          await repo.updateSourceCredentials(id, null);
          await credStore.delete(credentialRef);
        }
      });
    }
    _safeSetState(
      (s) => {
        ...s,
        id: (s[id] ?? const ScanProgress()).copyWith(
          running: false,
          cancelled: false,
        ),
      },
    );
  }

  /// 重新授权媒体源
  ///
  /// 调用系统选择器，若用户选择的原根目录一致则更新权限并触发刷新；
  /// 若用户选择了不同目录，展示安全的错误提示并引导用户通过“添加媒体源”操作。
  Future<void> reauthorizeSource(int id) async {
    final repo = ref.read(mediaLibraryRepositoryProvider);
    final source = await repo.getSource(id);

    final adapters = ref.read(sourceAdaptersProvider);
    final adapter = adapters[source.kind];
    if (adapter == null) {
      throw MediaSourceException(
        '未找到匹配的媒体源适配器: ${source.kind}',
        code: 'adapter_not_found',
      );
    }

    final selection = await adapter.pickDirectory(
      initialLocator: source.rootLocator,
    );
    if (selection == null) {
      return;
    }

    final isSameRoot = _checkSameRoot(
      source.kind,
      source.rootLocator,
      selection.rootLocator,
    );
    if (!isSameRoot) {
      const errorMsg = '所选目录与原媒体源根目录不一致，如需添加新目录请使用“添加媒体源”';
      _safeSetState(
        (s) => {
          ...s,
          id: (s[id] ?? const ScanProgress()).copyWith(error: errorMsg),
        },
      );
      throw const MediaSourceException(errorMsg, code: 'root_mismatch');
    }

    await refreshSource(id);
  }

  /// 将媒体文件解析为播放器可直接播放的资源
  ///
  /// 查询媒体文件 -> 检查所属启用的媒体源 -> 调用适配器解析播放 URI。
  /// UI 层不直接执行原生调用或数据库查询。已匹配剧集携带集名与按季集排序的播放列表。
  Future<PlaybackResource> resolvePlayback(int fileId) =>
      _resolvePlayback(fileId);

  Future<PlaybackResource> resolveDownloadedPlayback(int downloadId) async {
    final item = await ref.read(offlineDownloadStoreProvider).get(downloadId);
    if (item == null || item.parentId != null) {
      throw const MediaSourceException('未找到离线视频副本');
    }
    if (isStrmFile(item.name)) {
      throw const MediaSourceException('STRM 文件仅支持在线播放，请从影视库打开');
    }
    return _resolvePlayback(item.fileId, selectedDownload: item);
  }

  Future<PlaybackResource> _resolvePlayback(
    int fileId, {
    OfflineDownload? selectedDownload,
  }) async {
    final downloads = ref.read(offlineDownloadStoreProvider);
    final copy = selectedDownload ?? await downloads.completedFor(fileId);
    final local = copy == null ? null : await downloads.resource(copy);
    if (selectedDownload != null && local == null) {
      throw const MediaSourceException('离线视频副本不可用，请重新下载');
    }
    final repo = ref.read(mediaLibraryRepositoryProvider);
    final video = await repo.getVideo(fileId);
    if (video == null) {
      if (local != null) return local;
      throw const MediaSourceException('未找到指定视频记录', code: 'video_not_found');
    }

    try {
      final PlaybackResource resource;
      if (local != null) {
        resource = local;
      } else {
        final source = await repo.getSource(video.sourceId);
        if (!source.enabled) {
          throw const MediaSourceException(
            '该媒体源已被停用，无法播放',
            code: 'source_disabled',
          );
        }
        final adapter = ref.read(sourceAdaptersProvider)[source.kind];
        if (adapter == null) {
          throw MediaSourceException(
            '未找到匹配的媒体源适配器: ${source.kind}',
            code: 'adapter_not_found',
          );
        }
        if (isStrmFile(video.fileName)) {
          if (adapter is! MediaSidecarAdapter) {
            throw const MediaSourceException('该媒体源无法读取 STRM 文件');
          }
          resource = withStrmPlayback(
            PlaybackResource(
              uri: Uri(scheme: 'reelva-strm', path: '$fileId'),
              displayName: video.fileName,
            ),
            readBytes: (maxBytes) =>
                adapter.readBytes(source, video.externalId, maxBytes: maxBytes),
          );
        } else {
          resource = (await adapter.resolvePlayback(source, video.externalId))
              .copyWith(
                discoverSubtitles: () => discoverSourceSubtitles(
                  source: source,
                  adapter: adapter,
                  videoId: video.externalId,
                ),
              );
        }
      }
      final fileName = local == null && video.fileName.isNotEmpty
          ? video.fileName
          : resource.fileName;
      var displayName = fileName;
      final details = await repo.getWorkDetailsForFile(fileId);
      final playlist = <PlaybackPlaylistEntry>[];
      if (details != null) {
        final episodes = <(int, int), LibraryVersion>{};
        for (final version in details.versions) {
          if (version.episodeNumber == null) continue;
          final key = (version.seasonNumber ?? 1, version.episodeNumber!);
          final previous = episodes[key];
          if (previous == null ||
              version.fileId == fileId ||
              (previous.fileId != fileId &&
                  version.available &&
                  (!previous.available ||
                      (version.isOffline && !previous.isOffline) ||
                      (version.isOffline == previous.isOffline &&
                          version.sourceName == video.sourceName &&
                          previous.sourceName != video.sourceName)))) {
            episodes[key] = version;
          }
        }
        for (final version in episodes.values) {
          final title = version.episodeTitle?.trim();
          playlist.add(
            PlaybackPlaylistEntry(
              fileId: version.fileId,
              title: title == null || title.isEmpty
                  ? '第 ${version.episodeNumber} 集'
                  : title,
              available:
                  version.available ||
                  (local != null && version.fileId == fileId),
              seasonNumber: version.seasonNumber,
              episodeNumber: version.episodeNumber,
            ),
          );
        }
        if (playlist.isEmpty) {
          if (details.work.metadataSource != 'local' ||
              details.work.metadataLocked) {
            displayName = details.work.title;
          }
          playlist.add(
            PlaybackPlaylistEntry(
              fileId: fileId,
              title: displayName,
              available: local != null || video.available,
            ),
          );
        } else {
          final current = playlist.where((entry) => entry.fileId == fileId);
          if (current.isNotEmpty) displayName = current.first.displayTitle;
        }
      }
      return resource.copyWith(
        displayName: displayName,
        fileName: fileName,
        playlist: List.unmodifiable(playlist),
        libraryFileId: () => fileId,
        sourceId: video.sourceId,
      );
    } on MediaSourceException {
      rethrow;
    } catch (e, st) {
      AppLogger.instance.error(
        '解析播放资源失败: fileId=$fileId',
        error: e,
        stackTrace: st,
      );
      throw const MediaSourceException(
        '解析播放资源失败，文件可能已移动或源离线',
        code: 'playback_resolution_failed',
      );
    }
  }

  void _cancelWaitingCloudReads(int sourceId) {
    _cloudReadWaiters.removeWhere((waiter) {
      if (waiter.sourceId != sourceId) return false;
      waiter.granted.complete(false);
      return true;
    });
  }

  Future<_CloudDirectoryRead?> _queueCloudDirectoryRead(
    MediaSourceConfig source,
    MediaSourceAdapter adapter,
    String directory,
    bool Function() stopped,
  ) async {
    if (_activeCloudDirectoryReads < _maxCloudDirectoryReads) {
      _activeCloudDirectoryReads++;
    } else {
      final granted = Completer<bool>();
      _cloudReadWaiters.add((sourceId: source.id, granted: granted));
      if (!await granted.future) return null;
    }

    try {
      if (stopped()) return null;
      final entries = await _readCloudDirectory(
        source,
        adapter,
        directory,
        stopped,
      );
      return stopped() ? null : (entries: entries, failure: null);
    } catch (error, stackTrace) {
      return (entries: const <MediaEntry>[], failure: (error, stackTrace));
    } finally {
      if (_cloudReadWaiters.isEmpty) {
        _activeCloudDirectoryReads--;
      } else {
        _cloudReadWaiters.removeFirst().granted.complete(true);
      }
    }
  }

  Future<List<MediaEntry>> _readCloudDirectory(
    MediaSourceConfig source,
    MediaSourceAdapter adapter,
    String directory,
    bool Function() stopped,
  ) async {
    Future<List<MediaEntry>> read() => adapter
        .listEntries(source, directory)
        .takeWhile((_) => !stopped())
        .toList();

    try {
      return await read();
    } catch (error) {
      final retryable = switch (error) {
        MediaSourceException(:final code) => const {
          'network_timeout',
          'network_error',
          'timeout',
          'connection_failed',
          'unavailable',
        }.contains(code),
        DioException(:final type, :final error) =>
          const {
                DioExceptionType.connectionTimeout,
                DioExceptionType.sendTimeout,
                DioExceptionType.receiveTimeout,
              }.contains(type) ||
              error is SocketException ||
              error is HttpException,
        SocketException() || HttpException() => true,
        _ => false,
      };
      if (!retryable || stopped()) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 600));
      if (stopped()) return const [];
      return read();
    }
  }

  Future<void> _executeScan(
    int id,
    SourceRefreshMode mode,
    String? directoryId,
  ) async {
    final watch = Stopwatch()..start();
    final previousProgress = state[id];
    AppLogger.instance.info('开始扫描：sourceId=$id', module: '扫描');
    _safeSetState(
      (s) => {
        ...s,
        id: const ScanProgress(
          running: true,
          visited: 0,
          videos: 0,
          cancelled: false,
          error: null,
        ),
      },
    );

    final repo = ref.read(mediaLibraryRepositoryProvider);
    MediaSourceConfig source;
    try {
      source = await repo.getSource(id);
      if (directoryId != null &&
          (!source.isCloudSource ||
              !(await repo.failedCloudDirectories(source))
                  .contains(directoryId))) {
        _safeSetState(
          (s) => {...s, id: previousProgress ?? const ScanProgress()},
        );
        return;
      }
    } catch (e, st) {
      AppLogger.instance.error('获取媒体源配置失败: $id', error: e, stackTrace: st);
      _safeSetState(
        (s) => {
          ...s,
          id: (s[id] ?? const ScanProgress()).copyWith(
            running: false,
            error: '获取媒体源配置失败',
          ),
        },
      );
      return;
    }

    if (!source.enabled) {
      _safeSetState(
        (s) => {...s, id: s[id]!.copyWith(running: false, error: '媒体源已停用')},
      );
      return;
    }

    int scanId;
    try {
      scanId = await repo.beginScan(id);
    } catch (e, st) {
      AppLogger.instance.error('启动扫描事务失败: $id', error: e, stackTrace: st);
      _safeSetState(
        (s) => {...s, id: s[id]!.copyWith(running: false, error: '无法启动扫描')},
      );
      return;
    }

    final adapters = ref.read(sourceAdaptersProvider);
    final adapter = adapters[source.kind];
    if (adapter == null) {
      const msg = '未找到匹配的媒体源适配器';
      await repo.failScan(id, msg);
      _safeSetState(
        (s) => {...s, id: s[id]!.copyWith(running: false, error: msg)},
      );
      return;
    }

    final validExtensions = source.indexedExtensions;
    final excludedDirs = source.excludedDirectories
        .map((e) => e.toLowerCase())
        .toSet();

    final scanRoot = directoryId ?? source.rootLocator;
    final isSubtreeRetry = scanRoot != source.rootLocator;
    final nfoContexts = <String, NfoDirectoryContext?>{};
    final nfoService = ref.read(nfoServiceProvider);
    final queue = Queue<String>();
    queue.add(scanRoot);
    final cloudReads = Queue<Future<_CloudDirectoryRead?>>();
    var stopCloudReads = false;
    bool cloudReadsStopped() => stopCloudReads || _cancellations[id] == true;
    Future<void> drainCloudReads() async {
      stopCloudReads = true;
      _cancelWaitingCloudReads(id);
      await Future.wait(cloudReads);
    }

    final directoryPaths = <String, List<String>>{scanRoot: []};
    final visitedDirIds = <String>{scanRoot};
    int visitedCount = 0;
    int videoCount = 0;
    int failedDirectories = 0;
    final batch = <MediaEntry>[];
    const batchSize = 100;
    void reportNfoError(String message) =>
        ref.read(nfoControllerProvider.notifier).reportError(message);

    try {
      while (queue.isNotEmpty) {
        if (_cancellations[id] == true) {
          break;
        }

        if (source.isCloudSource) {
          // 只预读队首的几个目录，返回列表仍按目录逐个提交。
          for (final directory
              in queue
                  .skip(cloudReads.length)
                  .take(_maxCloudDirectoryReads - cloudReads.length)) {
            cloudReads.add(
              _queueCloudDirectoryRead(
                source,
                adapter,
                directory,
                cloudReadsStopped,
              ),
            );
          }
        }
        final currentDirId = queue.removeFirst();
        visitedCount++;
        _safeSetState(
          (s) => {
            ...s,
            id: s[id]!.copyWith(visited: visitedCount, videos: videoCount),
          },
        );

        final directoryEntries = <MediaEntry>[];
        final childDirectories = <String>[];
        final Stream<MediaEntry> stream;
        if (source.isCloudSource) {
          final read = await cloudReads.removeFirst();
          if (read == null || _cancellations[id] == true) break;
          if (read.failure case (final error, final stackTrace)) {
            final code = error is MediaSourceException
                ? error.code ?? 'directory_read_failed'
                : 'directory_read_failed';
            await repo.failCloudDirectory(source, currentDirId, code);
            if (currentDirId == source.rootLocator ||
                const {
                  'unauthorized',
                  'invalid_token',
                  'invalid_grant',
                  'authentication_failed',
                  'credential_not_found',
                  'credential_corrupt',
                }.contains(code)) {
              if (!isSubtreeRetry) Error.throwWithStackTrace(error, stackTrace);
              await drainCloudReads();
              break;
            }
            failedDirectories++;
            AppLogger.instance.warning(
              '跳过读取失败的目录：sourceId=$id，目录=$currentDirId，错误=$code',
              module: '扫描',
            );
            continue;
          }
          stream = Stream.fromIterable(read.entries);
        } else {
          stream = adapter.listEntries(source, currentDirId);
        }
        await for (var entry in stream) {
          if (_cancellations[id] == true) {
            break;
          }

          // 忽略点开头的隐藏文件与目录
          if (entry.name.startsWith('.')) {
            continue;
          }

          if (source.kind == 'androidSaf') {
            final path = [...directoryPaths[currentDirId]!, entry.name];
            if (entry.isDirectory) directoryPaths[entry.externalId] = path;
            entry = MediaEntry(
              externalId: entry.externalId,
              locator: Uri(
                scheme: 'reelva-index',
                pathSegments: path,
              ).toString(),
              name: entry.name,
              isDirectory: entry.isDirectory,
              size: entry.size,
              modifiedAt: entry.modifiedAt,
              etag: entry.etag,
            );
          }
          directoryEntries.add(entry);
          if (entry.isDirectory) {
            if (excludedDirs.contains(entry.name.toLowerCase())) {
              continue;
            }

            if (visitedDirIds.add(entry.externalId)) {
              queue.add(entry.externalId);
              childDirectories.add(entry.externalId);
              batch.add(entry);
            }
          } else {
            final ext = p
                .extension(entry.name)
                .replaceFirst('.', '')
                .toLowerCase();
            if (validExtensions.contains(ext)) {
              videoCount++;
              batch.add(entry);
            }
          }

          if (!source.isCloudSource && batch.length >= batchSize) {
            if (_cancellations[id] == true) {
              break;
            }
            await repo.applyScanBatch(id, scanId, batch);
            batch.clear();
            _safeSetState(
              (s) => {
                ...s,
                id: s[id]!.copyWith(visited: visitedCount, videos: videoCount),
              },
            );
          }
        }
        if (_cancellations[id] != true) {
          final NfoDirectoryContext? context;
          var inherited = nfoContexts.remove(currentDirId);
          if (source.isCloudSource) {
            final changed = await repo.reconcileCloudDirectory(
              source,
              scanId,
              currentDirId,
              batch,
            );
            batch.clear();
            if (_cancellations[id] == true) break;
            if (isSubtreeRetry &&
                currentDirId == scanRoot &&
                (changed.isNotEmpty || childDirectories.isNotEmpty)) {
              inherited = await nfoService.inheritedCloudDirectoryContext(
                source,
                currentDirId,
                directoryEntries,
                readDirectory: (parent) async {
                  final read = await _queueCloudDirectoryRead(
                    source,
                    adapter,
                    parent,
                    cloudReadsStopped,
                  );
                  if (read?.failure case (final error, final stackTrace)) {
                    AppLogger.instance.warning(
                      '重试扫描时读取父目录元数据失败',
                      module: '扫描',
                      error: error,
                      stackTrace: stackTrace,
                    );
                    reportNfoError('读取父目录 NFO 失败，请检查网络或目录权限');
                    return null;
                  }
                  return read?.entries;
                },
                onError: reportNfoError,
              );
              if (_cancellations[id] == true) break;
            }
            context = adapter is MediaSidecarAdapter
                ? await nfoService.refreshCloudDirectory(
                    source,
                    currentDirId,
                    directoryEntries,
                    changedEntryIds: mode == SourceRefreshMode.normal
                        ? changed
                        : null,
                    inherited: inherited,
                    onError: reportNfoError,
                  )
                : inherited;
          } else {
            if (batch.isNotEmpty) {
              await repo.applyScanBatch(id, scanId, batch);
              batch.clear();
            }
            context = await nfoService.importDirectory(
              source,
              currentDirId,
              directoryEntries,
              inherited: inherited,
              onError: reportNfoError,
            );
          }
          for (final child in childDirectories) {
            nfoContexts[child] = context;
          }
        }
        _safeSetState(
          (s) => {
            ...s,
            id: s[id]!.copyWith(visited: visitedCount, videos: videoCount),
          },
        );
      }

      if (_cancellations[id] == true) {
        await drainCloudReads();
        _safeSetState(
          (s) => {
            ...s,
            id: s[id]!.copyWith(
              running: false,
              cancelled: true,
              visited: visitedCount,
              videos: videoCount,
            ),
          },
        );
        return;
      }

      if (batch.isNotEmpty) {
        await repo.applyScanBatch(id, scanId, batch);
        batch.clear();
      }

      if (isSubtreeRetry) {
        failedDirectories = (await repo.failedCloudDirectories(source)).length;
      }

      if (_cancellations[id] == true) {
        _safeSetState(
          (s) => {
            ...s,
            id: s[id]!.copyWith(
              running: false,
              cancelled: true,
              visited: visitedCount,
              videos: videoCount,
            ),
          },
        );
        return;
      }

      // 单目录重试完成后，原先中断整源扫描的错误仍需整源刷新来确认恢复。
      final error =
          isSubtreeRetry && !ScanProgress.isPartialError(source.errorMessage)
          ? source.errorMessage
          : null;
      final scanError =
          error ??
          (failedDirectories > 0
              ? ScanProgress.partialErrorMessage(failedDirectories)
              : null);
      if (scanError != null) {
        await repo.failScan(id, scanError);
        await repo.recognizePendingFiles();
      } else {
        await repo.finishScan(
          id,
          scanId,
          markUnseenUnavailable: !source.isCloudSource,
        );
      }
      AppLogger.instance.info(
        '扫描结束：sourceId=$id，目录=$visitedCount，视频=$videoCount，失败目录=$failedDirectories，耗时=${watch.elapsedMilliseconds}ms',
        module: '扫描',
      );
      _safeSetState(
        (s) => {
          ...s,
          id: s[id]!.copyWith(
            running: false,
            cancelled: false,
            visited: visitedCount,
            videos: videoCount,
            failedDirectories: error == null ? failedDirectories : 0,
            error: scanError,
            clearError: scanError == null,
          ),
        },
      );
    } catch (e, st) {
      await drainCloudReads();
      if (_cancellations[id] == true) {
        _safeSetState(
          (s) => {
            ...s,
            id: (s[id] ?? const ScanProgress()).copyWith(
              running: false,
              cancelled: true,
              clearError: true,
            ),
          },
        );
        return;
      }
      AppLogger.instance.error(
        '扫描媒体源失败: $id',
        module: '扫描',
        error: e,
        stackTrace: st,
      );
      final safeMessage = e is MediaSourceException
          ? e.message
          : '扫描媒体源失败，请检查网络或目录权限';
      try {
        await repo.failScan(id, safeMessage);
      } catch (err, s) {
        AppLogger.instance.error('更新扫描失败状态出错', error: err, stackTrace: s);
      }
      _safeSetState(
        (s) => {
          ...s,
          id: (s[id] ?? const ScanProgress()).copyWith(
            running: false,
            error: safeMessage,
          ),
        },
      );
    } finally {
      if (_cancellations[id] == true) {
        AppLogger.instance.info(
          '扫描取消：sourceId=$id，目录=$visitedCount，视频=$videoCount，耗时=${watch.elapsedMilliseconds}ms',
          module: '扫描',
        );
        if (videoCount > 0) repo.schedulePendingRecognition();
      }
    }
  }

  bool _checkSameRoot(String kind, String originalRoot, String newRoot) {
    if (kind == 'local') {
      final normOriginal = p
          .normalize(originalRoot)
          .replaceAll(r'\', '/')
          .toLowerCase();
      final normNew = p.normalize(newRoot).replaceAll(r'\', '/').toLowerCase();
      return normOriginal == normNew;
    }
    try {
      final origSanitized = sanitizeAndValidateRootLocator(
        kind: kind,
        rawInput: originalRoot,
      );
      final newSanitized = sanitizeAndValidateRootLocator(
        kind: kind,
        rawInput: newRoot,
      );
      return origSanitized == newSanitized;
    } catch (_) {
      return originalRoot.trim() == newRoot.trim();
    }
  }

  String _defaultNameForLocator(String kind, String locator) {
    switch (kind) {
      case 'webdav':
        final uri = Uri.tryParse(locator);
        if (uri != null && uri.host.isNotEmpty) {
          final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
          if (segments.isNotEmpty) {
            return '${uri.host}/${segments.last}';
          }
          return uri.host;
        }
        return 'WebDAV 源';
      case 'smb':
        final uri = Uri.tryParse(locator);
        if (uri != null && uri.host.isNotEmpty) {
          return '${uri.host}${uri.path}';
        }
        return 'SMB 源';
      default:
        return '远程媒体源';
    }
  }
}
