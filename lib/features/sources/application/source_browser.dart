import 'package:path/path.dart' as p;

import '../domain/media_source_adapter.dart';
import '../domain/source_models.dart';

typedef _DirectoryResult = ({
  List<MediaEntry> entries,
  bool? cachedRefreshFailed,
});

class BrowsedMediaFile {
  const BrowsedMediaFile({
    required this.entry,
    required this.directoryIds,
    required this.directoryNames,
  });

  final MediaEntry entry;
  final List<String> directoryIds;
  final List<String> directoryNames;
}

/// 复用各协议的目录枚举，保留 SAF 等不透明目录标识。
class SourceBrowser {
  SourceBrowser({
    required this.source,
    required this.adapter,
    Set<String>? extensions,
    this.cachedDirectory,
  }) : _extensions = extensions ?? source.indexedExtensions;

  final MediaSourceConfig source;
  final MediaSourceAdapter adapter;
  final Future<CachedMediaDirectory?> Function(String directoryId)?
  cachedDirectory;
  final Set<String> _extensions;
  final Map<String, Future<_DirectoryResult>> _directories = {};
  final Map<String, _DirectoryResult> _completedDirectories = {};

  /// null 表示实时清单，布尔值表示所用本机缓存是否有未完成的刷新。
  bool? cachedRefreshFailed(String id) =>
      _completedDirectories[id]?.cachedRefreshFailed;

  Future<List<MediaEntry>> listDirectory(
    String id, {
    bool refresh = false,
  }) async {
    if (refresh) refreshDirectory(id);
    final request = _directories[id] ??= _readDirectory(id, refresh: refresh);
    try {
      final result = await request;
      if (identical(_directories[id], request)) {
        _completedDirectories[id] = result;
      }
      return result.entries;
    } catch (_) {
      if (identical(_directories[id], request)) _directories.remove(id);
      rethrow;
    }
  }

  void refreshDirectory(String id) {
    _directories.remove(id);
    _completedDirectories.remove(id);
  }

  /// 目录均已读取时返回真实文件集合，供父目录计算全选与部分选中。
  Set<String>? cachedFileIdsUnder(
    String id, {
    Iterable<String> ancestors = const [],
  }) {
    final visited = ancestors.toSet();
    final queue = [id];
    final files = <String>{};
    for (var index = 0; index < queue.length; index++) {
      final directory = queue[index];
      if (!visited.add(directory)) continue;
      final entries = _completedDirectories[directory]?.entries;
      if (entries == null) return null;
      for (final entry in entries) {
        if (entry.isDirectory) {
          queue.add(entry.externalId);
        } else {
          files.add(entry.externalId);
        }
      }
    }
    return files;
  }

  Future<_DirectoryResult> _readDirectory(
    String id, {
    required bool refresh,
  }) async {
    final cached = await cachedDirectory?.call(id);
    List<MediaEntry> listing;
    bool? refreshFailed;
    if (cached != null && !refresh) {
      listing = cached.entries;
      refreshFailed = cached.refreshFailed;
    } else {
      try {
        listing = await adapter.listEntries(source, id).toList();
      } catch (_) {
        if (cached == null) rethrow;
        listing = cached.entries;
        refreshFailed = true;
      }
    }
    final excluded = source.excludedDirectories
        .map((directory) => directory.toLowerCase())
        .toSet();
    final entries = listing.where((entry) {
      if (entry.name.startsWith('.')) return false;
      if (entry.isDirectory) {
        return !excluded.contains(entry.name.toLowerCase());
      }
      return _extensions.contains(
        p.extension(entry.name).replaceFirst('.', '').toLowerCase(),
      );
    }).toList();
    entries.sort((a, b) {
      if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return (entries: entries, cachedRefreshFailed: refreshFailed);
  }

  Future<List<BrowsedMediaFile>> collectFiles({
    required List<String> directoryIds,
    required List<String> directoryNames,
  }) async {
    final visited = directoryIds.take(directoryIds.length - 1).toSet();
    final files = <String, BrowsedMediaFile>{};
    final queue = [(directoryIds, directoryNames)];
    for (var index = 0; index < queue.length; index++) {
      final (ids, names) = queue[index];
      if (!visited.add(ids.last)) continue;
      for (final entry in await listDirectory(ids.last)) {
        if (entry.isDirectory) {
          queue.add(([...ids, entry.externalId], [...names, entry.name]));
        } else {
          files.putIfAbsent(
            entry.externalId,
            () => BrowsedMediaFile(
              entry: entry,
              directoryIds: ids,
              directoryNames: names,
            ),
          );
        }
      }
    }
    return files.values.toList();
  }
}
