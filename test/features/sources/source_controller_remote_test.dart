import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:reelva/core/database/app_database.dart';
import 'package:reelva/features/library/infrastructure/media_library_repository.dart';
import 'package:reelva/features/player/domain/playback_resource.dart';
import 'package:reelva/features/sources/application/source_providers.dart';
import 'package:reelva/features/sources/domain/media_source_adapter.dart';
import 'package:reelva/features/sources/domain/source_models.dart';
import 'package:reelva/features/sources/infrastructure/remote_credentials_store.dart';

import 'infrastructure/remote_credentials_store_test.dart';

class FakeRemoteSourceAdapter implements MediaSourceAdapter {
  FakeRemoteSourceAdapter({required this.kind});

  @override
  final String kind;

  PlaybackResource? playbackToReturn;
  int resolveCount = 0;
  Completer<void>? scanGate;
  Object? listError;

  @override
  Future<DirectorySelection?> pickDirectory({String? initialLocator}) async {
    throw const MediaSourceException('Remote requires manual configuration');
  }

  @override
  Stream<MediaEntry> listEntries(
    MediaSourceConfig source,
    String directoryId,
  ) async* {
    if (scanGate != null) await scanGate!.future;
    if (listError != null) throw listError!;
  }

  @override
  Future<MediaStat> stat(MediaSourceConfig source, String entryId) async {
    return const MediaStat();
  }

  @override
  Future<PlaybackResource> resolvePlayback(
    MediaSourceConfig source,
    String entryId,
  ) async {
    resolveCount++;
    return playbackToReturn ??
        PlaybackResource(
          uri: Uri.parse('http://127.0.0.1:8080/stream/$entryId'),
          displayName: 'Remote Movie',
        );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late MediaLibraryRepository repo;
  late FakeFlutterSecureStorage fakeStorage;
  late RemoteCredentialsStore credStore;
  late FakeRemoteSourceAdapter webdavAdapter;
  late ProviderContainer container;

  setUp(() {
    db = AppDatabase(executor: NativeDatabase.memory());
    repo = MediaLibraryRepository(db);
    fakeStorage = FakeFlutterSecureStorage();
    credStore = RemoteCredentialsStore(storage: fakeStorage);
    webdavAdapter = FakeRemoteSourceAdapter(kind: 'webdav');

    container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(db),
        mediaLibraryRepositoryProvider.overrideWithValue(repo),
        remoteCredentialsStoreProvider.overrideWithValue(credStore),
        sourceAdaptersProvider.overrideWithValue({'webdav': webdavAdapter}),
      ],
    );
  });

  tearDown(() async {
    final controller = container.read(sourceControllerProvider.notifier);
    final runningIds = container
        .read(sourceControllerProvider)
        .entries
        .where((entry) => entry.value.running)
        .map((entry) => entry.key)
        .toList();
    for (final id in runningIds) {
      await controller.refreshSource(id);
    }
    container.dispose();
    await db.close();
  });

  group('SourceController 远程媒体源管理', () {
    test('远程源保存后立即返回，首次扫描失败保留媒体源与安全凭据', () async {
      webdavAdapter.scanGate = Completer<void>();
      webdavAdapter.listError = const MediaSourceException('目录访问失败');
      final controller = container.read(sourceControllerProvider.notifier);
      final source = await controller.addRemoteSource(
        kind: 'webdav',
        rootUrl: 'https://nas.example.com/media/',
        credentials: const RemoteCredentials(username: 'user', password: 'pwd'),
      );
      expect(
        container.read(sourceControllerProvider)[source.id]!.running,
        isTrue,
      );
      expect((await repo.getSource(source.id)).enabled, isTrue);
      webdavAdapter.scanGate!.complete();
      await controller.refreshSource(source.id);

      expect(
        container.read(sourceControllerProvider)[source.id]!.error,
        '目录访问失败',
      );
      expect((await repo.getSource(source.id)).enabled, isTrue);
      expect((await credStore.read(source.credentialRef)).username, 'user');
    });
    test('addRemoteSource 创建 WebDAV 源并安全持久化凭据', () async {
      final controller = container.read(sourceControllerProvider.notifier);

      final source = await controller.addRemoteSource(
        kind: 'webdav',
        rootUrl: 'https://nas.local:5005/dav/media',
        name: 'NAS 电影',
        credentials: const RemoteCredentials(
          username: 'admin',
          password: 'dav_password_456',
        ),
      );

      // 验证定位符已清洗，无密码泄漏
      expect(source.rootLocator, 'https://nas.local:5005/dav/media/');
      expect(source.credentialRef, isNotNull);

      // 验证安全存储已写入对应凭据
      final creds = await credStore.read(source.credentialRef);
      expect(creds.username, 'admin');
      expect(creds.password, 'dav_password_456');

      // 验证数据库记录正确持久化
      final saved = await repo.getSource(source.id);
      expect(saved.name, 'NAS 电影');
      expect(saved.credentialRef, source.credentialRef);
    });

    test('WebDAV 同地址可添加不同账号，重复添加同一账号只更新该源', () async {
      final controller = container.read(sourceControllerProvider.notifier);
      const rootUrl = 'https://dav.test.org/media/';
      const initialCredentials = RemoteCredentials(
        username: 'user1',
        password: 'pass1',
      );
      const secondCredentials = RemoteCredentials(
        username: 'user2',
        password: 'pass2',
      );

      final initial = await controller.addRemoteSource(
        kind: 'webdav',
        rootUrl: rootUrl,
        name: '初始源',
        credentials: initialCredentials,
      );
      final second = await controller.addRemoteSource(
        kind: 'webdav',
        rootUrl: rootUrl,
        name: '第二个源',
        credentials: secondCredentials,
      );
      expect(second.id, isNot(initial.id));
      expect(second.credentialRef, isNot(initial.credentialRef));
      expect(await credStore.read(initial.credentialRef), initialCredentials);
      expect(await credStore.read(second.credentialRef), secondCredentials);

      final updatedCredentials = initialCredentials.copyWith(
        password: 'newPass1',
      );
      final updated = await controller.addRemoteSource(
        kind: 'webdav',
        rootUrl: rootUrl,
        name: '更新后源',
        credentials: updatedCredentials,
      );

      expect(updated.id, initial.id);
      expect(updated.credentialRef, initial.credentialRef);
      expect(await credStore.read(updated.credentialRef), updatedCredentials);
      expect(await credStore.read(second.credentialRef), secondCredentials);
      final allSources = await repo.watchSources().first;
      expect(
        {for (final source in allSources) source.id: source.name},
        {initial.id: '更新后源', second.id: '第二个源'},
      );
    });

    test('updateCredentials 更新凭据并在切换至匿名时删除安全存储记录', () async {
      final controller = container.read(sourceControllerProvider.notifier);

      final source = await controller.addRemoteSource(
        kind: 'webdav',
        rootUrl: 'https://nas.example.com/dav/',
        credentials: const RemoteCredentials(
          username: 'test',
          password: 'secret',
        ),
      );
      final oldRef = source.credentialRef!;

      // 更新为匿名凭据
      await controller.updateCredentials(
        source.id,
        const RemoteCredentials.anonymous(),
      );

      // 原凭据已从存储中安全删除
      expect(
        () => credStore.read(oldRef),
        throwsA(
          isA<MediaSourceException>().having(
            (e) => e.code,
            'code',
            'credential_not_found',
          ),
        ),
      );

      // 数据库中的 credential_ref 置空
      final reloaded = await repo.getSource(source.id);
      expect(reloaded.credentialRef, isNull);
    });

    test('removeSource 删除安全凭据并软停用源，保留历史与数据', () async {
      final controller = container.read(sourceControllerProvider.notifier);

      final source = await controller.addRemoteSource(
        kind: 'webdav',
        rootUrl: 'https://nas.example.com/dav/',
        credentials: const RemoteCredentials(username: 'user', password: 'pwd'),
      );
      final credRef = source.credentialRef!;

      await controller.removeSource(source.id);

      // 安全凭据已删除
      expect(
        () => credStore.read(credRef),
        throwsA(isA<MediaSourceException>()),
      );

      // 媒体源状态变为 enabled = false
      final sources = await repo.watchSources().first;
      expect(sources, isEmpty); // watchSources 仅暴露 enabled == true

      final disabledSource = await repo.getSource(source.id);
      expect(disabledSource.enabled, isFalse);
      expect(disabledSource.credentialRef, isNull);
    });

    test('removeSource 删除安全凭据失败时抛出异常且保留源处于启用状态以便重试', () async {
      final controller = container.read(sourceControllerProvider.notifier);

      final source = await controller.addRemoteSource(
        kind: 'webdav',
        rootUrl: 'https://nas.example.com/dav/',
        credentials: const RemoteCredentials(username: 'user', password: 'pwd'),
      );
      final credRef = source.credentialRef!;

      fakeStorage.shouldThrowOnDelete = true;

      expect(
        () => controller.removeSource(source.id),
        throwsA(
          isA<MediaSourceException>().having(
            (e) => e.code,
            'code',
            'credential_storage_failed',
          ),
        ),
      );

      final remaining = await repo.getSource(source.id);
      expect(remaining.enabled, isTrue);
      expect(remaining.credentialRef, credRef);
    });
  });
}
