import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../sources/domain/media_sidecar_adapter.dart';
import '../../sources/domain/source_models.dart';
import '../domain/playback_resource.dart';
import 'android_media_documents.dart';

const _maxStrmBytes = 64 * 1024;
const _invalidStrm = PlaybackResourceException(
  'STRM 文件须包含一行有效的 HTTP 或 HTTPS 视频地址',
  code: 'strm_invalid_url',
);
final _invalidUrlCharacters = RegExp(r'[\x00-\x1f\x7f|]');

/// 保留文本文件作为逻辑资源，每次起播时读取当前的目标地址。
PlaybackResource withStrmPlayback(
  PlaybackResource resource, {
  Future<Uint8List> Function(int maxBytes)? readBytes,
  AndroidMediaDocuments documents = const AndroidMediaDocuments(),
}) {
  if (!resource.isStrm) return resource;
  return resource.copyWith(
    prepare: () async {
      final Uint8List bytes;
      try {
        bytes = await (readBytes != null
            ? readBytes(_maxStrmBytes)
            : resource.uri.isScheme('content')
            ? documents.readBytes(resource.uri, maxBytes: _maxStrmBytes)
            : collectSidecarBytes(
                File.fromUri(resource.uri).openRead(),
                _maxStrmBytes,
              ));
      } catch (error) {
        switch (error) {
          case MediaSourceException(code: 'file_too_large') ||
              MediaDocumentException(code: 'FILE_TOO_LARGE'):
            throw const PlaybackResourceException(
              'STRM 文件超过 64 KiB',
              code: 'strm_too_large',
            );
          case MediaSourceException() ||
              MediaDocumentException() ||
              FileSystemException() ||
              ArgumentError():
            throw const PlaybackResourceException(
              '无法读取 STRM 文件，请检查文件位置或访问权限',
              code: 'strm_read_failed',
            );
          default:
            rethrow;
        }
      }
      return PlaybackResource(
        uri: _parseStrm(bytes),
        displayName: resource.displayName,
        fileName: resource.fileName,
      );
    },
  );
}

Uri _parseStrm(Uint8List bytes) {
  final String text;
  try {
    text = utf8.decode(bytes);
  } on FormatException {
    throw const PlaybackResourceException(
      'STRM 文件须使用 UTF-8 编码',
      code: 'strm_invalid_encoding',
    );
  }
  final lines = const LineSplitter()
      .convert(text)
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty)
      .toList();
  if (lines.length != 1 || _invalidUrlCharacters.hasMatch(lines.single)) {
    throw _invalidStrm;
  }
  final uri = Uri.tryParse(lines.single);
  if (uri == null ||
      (!uri.isScheme('http') && !uri.isScheme('https')) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    throw _invalidStrm;
  }
  return uri;
}
