import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/database/app_database.dart';
import '../../core/database/tables.dart';
import '../../core/logging/app_logger.dart';
import '../../shared/widgets/empty_state_view.dart';
import '../../shared/widgets/glass_widgets.dart';
import '../sources/application/source_providers.dart';
import '../sources/domain/source_models.dart';
import 'offline_download_providers.dart';

class DownloadsPage extends ConsumerStatefulWidget {
  const DownloadsPage({super.key});

  @override
  ConsumerState<DownloadsPage> createState() => _DownloadsPageState();
}

class _DownloadsPageState extends ConsumerState<DownloadsPage> {
  final _busy = <int>{};

  Future<void> _act(int id, Future<void> Function() action) async {
    if (_busy.contains(id)) return;
    setState(() => _busy.add(id));
    try {
      await action();
    } catch (error, stack) {
      AppLogger.instance.error(
        '操作下载任务失败',
        error: error.runtimeType,
        stackTrace: stack,
      );
      if (mounted) {
        _message(error is MediaSourceException ? error.message : '操作未完成，请重试');
      }
    } finally {
      if (mounted) setState(() => _busy.remove(id));
    }
  }

  void _message(String text) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _open(OfflineDownload item) async {
    final resource = await ref
        .read(sourceControllerProvider.notifier)
        .resolveDownloadedPlayback(item.id);
    if (mounted) await context.push<void>('/player', extra: resource);
  }

  Future<void> _delete(OfflineDownload item) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除本机副本？'),
        content: Text(item.name),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      await ref.read(offlineDownloadControllerProvider).delete(item.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final downloads = ref.watch(offlineDownloadsProvider);
    final totalBytes = downloads.value?.fold<int>(
      0,
      (sum, item) => sum + item.downloadedBytes,
    );
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: GlassBackground(
        child: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                maxWidth: ReelvaDesign.contentMaxWidth,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  GlassPageHeader(
                    title: '下载管理',
                    subtitle: totalBytes == null
                        ? null
                        : '本机已占用 ${_formatBytes(totalBytes)}',
                    leading: GlassIconButton(
                      tooltip: '返回',
                      icon: Icons.arrow_back,
                      onPressed: () =>
                          context.canPop() ? context.pop() : context.go('/'),
                    ),
                  ),
                  Expanded(
                    child: downloads.when(
                      loading: () =>
                          const Center(child: CircularProgressIndicator()),
                      error: (_, _) => EmptyStateView(
                        icon: Icons.error_outline,
                        title: '下载队列加载失败',
                        message: '请稍后重试。',
                        actionLabel: '重试',
                        onAction: () =>
                            ref.invalidate(offlineDownloadsProvider),
                      ),
                      data: _buildList,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildList(List<OfflineDownload> downloads) {
    if (downloads.isEmpty) {
      return const EmptyStateView(
        icon: Icons.download_for_offline_outlined,
        title: '暂无下载',
        message: '可从作品详情下载电影版本、分集及同目录字幕。',
      );
    }
    final parents = <OfflineDownload>[];
    final children = <int, List<OfflineDownload>>{};
    for (final item in downloads) {
      final parent = item.parentId;
      if (parent == null) {
        parents.add(item);
      } else {
        (children[parent] ??= []).add(item);
      }
    }
    return ListView.separated(
      padding: const EdgeInsets.all(ReelvaDesign.space24),
      itemCount: parents.length,
      separatorBuilder: (_, _) => const SizedBox(height: ReelvaDesign.space12),
      itemBuilder: (context, index) {
        final item = parents[index];
        return GlassCard(
          padding: const EdgeInsets.all(ReelvaDesign.space12),
          child: Column(
            children: [
              _buildItem(item),
              for (final subtitle
                  in children[item.id] ?? const <OfflineDownload>[]) ...[
                const Divider(),
                _buildItem(subtitle),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildItem(OfflineDownload item) {
    final controller = ref.read(offlineDownloadControllerProvider);
    final disabled =
        _busy.contains(item.id) || item.state == OfflineDownloadState.deleting;
    final total = item.totalBytes;
    final state = switch (item.state) {
      OfflineDownloadState.queued => '排队中',
      OfflineDownloadState.running => '下载中',
      OfflineDownloadState.pausing => '正在暂停',
      OfflineDownloadState.paused => '已暂停',
      OfflineDownloadState.failed => '失败',
      OfflineDownloadState.completed => '已完成',
      OfflineDownloadState.deleting => '正在删除',
      OfflineDownloadState.deleteFailed => '删除失败',
    };
    Widget action(
      String label,
      IconData icon,
      Future<void> Function() callback,
    ) => IconButton(
      tooltip: label,
      icon: Icon(icon),
      onPressed: disabled ? null : () => _act(item.id, callback),
    );

    return Padding(
      padding: EdgeInsets.only(
        left: item.parentId == null ? 0 : ReelvaDesign.space16,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ListTile(
            contentPadding: EdgeInsets.zero,
            dense: item.parentId != null,
            leading: Icon(
              item.parentId == null
                  ? Icons.movie_outlined
                  : Icons.subtitles_outlined,
            ),
            title: Text(item.name),
            subtitle: Text(
              '$state · ${_formatBytes(item.downloadedBytes)}'
              '${total != null && item.state != OfflineDownloadState.completed ? ' / ${_formatBytes(total)}' : ''}'
              '${item.error == null ? '' : '\n${item.error}'}',
            ),
          ),
          if (item.state == OfflineDownloadState.running ||
              item.state == OfflineDownloadState.paused && total != null)
            LinearProgressIndicator(
              value: total == null || total <= 0
                  ? null
                  : (item.downloadedBytes / total).clamp(0.0, 1.0),
            ),
          Align(
            alignment: Alignment.centerRight,
            child: Wrap(
              children: [
                if (item.state == OfflineDownloadState.completed &&
                    item.parentId == null)
                  action('离线播放', Icons.play_arrow_rounded, () => _open(item)),
                if (item.state == OfflineDownloadState.running ||
                    item.state == OfflineDownloadState.queued)
                  action(
                    '暂停',
                    Icons.pause_rounded,
                    () => controller.pause(item.id),
                  ),
                if (item.state == OfflineDownloadState.queued)
                  action('启动下载队列', Icons.play_arrow_rounded, () async {
                    if (!await controller.schedule(
                          requestNotifications: true,
                        ) &&
                        mounted) {
                      _message('系统暂未启动下载，请重试');
                    }
                  }),
                if (item.state == OfflineDownloadState.paused ||
                    item.state == OfflineDownloadState.failed)
                  action(
                    item.state == OfflineDownloadState.failed ? '重试' : '继续',
                    item.state == OfflineDownloadState.failed
                        ? Icons.refresh_rounded
                        : Icons.play_arrow_rounded,
                    () async {
                      if (!await controller.resume(item.id) && mounted) {
                        _message('系统暂未启动下载，请重试');
                      }
                    },
                  ),
                action(
                  item.state == OfflineDownloadState.deleteFailed
                      ? '重试删除'
                      : '删除本机副本',
                  Icons.delete_outline,
                  () => _delete(item),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

String _formatBytes(int bytes) {
  var size = bytes.toDouble();
  for (final unit in ['B', 'KiB', 'MiB', 'GiB', 'TiB']) {
    if (size < 1024 || unit == 'TiB') {
      return '${size.toStringAsFixed(unit == 'B' ? 0 : 1)} $unit';
    }
    size /= 1024;
  }
  return '$bytes B';
}
