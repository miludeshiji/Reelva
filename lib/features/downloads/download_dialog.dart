import 'package:flutter/material.dart';

import '../sources/domain/source_models.dart';
import 'offline_download_providers.dart';

class DownloadDialog extends StatefulWidget {
  const DownloadDialog({
    super.key,
    required this.controller,
    required this.fileId,
    required this.fileName,
  });

  final OfflineDownloadController controller;
  final int fileId;
  final String fileName;

  @override
  State<DownloadDialog> createState() => _DownloadDialogState();
}

class _DownloadDialogState extends State<DownloadDialog> {
  List<MediaEntry>? _subtitles;
  final _selected = <MediaEntry>{};
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _loadSubtitles();
  }

  Future<void> _loadSubtitles() async {
    try {
      final subtitles = await widget.controller.subtitles(widget.fileId);
      if (mounted) setState(() => _subtitles = subtitles);
    } catch (_) {
      // 目录权限不影响单独下载视频。
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('离线下载'),
    content: SizedBox(
      width: 440,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(widget.fileName),
          const SizedBox(height: 12),
          Text('同目录字幕（可选）', style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 8),
          if (_loading)
            const LinearProgressIndicator()
          else if (_subtitles == null)
            const Text('无法读取字幕列表，仍可下载视频。')
          else if (_subtitles!.isEmpty)
            const Text('同目录没有可用的外挂字幕。')
          else
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 240),
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: _subtitles!.length,
                itemBuilder: (context, index) {
                  final subtitle = _subtitles![index];
                  return CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    value: _selected.contains(subtitle),
                    title: Text(subtitle.name),
                    onChanged: (checked) => setState(() {
                      if (checked == true) {
                        _selected.add(subtitle);
                      } else {
                        _selected.remove(subtitle);
                      }
                    }),
                  );
                },
              ),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, _selected.toList()),
        child: const Text('下载'),
      ),
    ],
  );
}
